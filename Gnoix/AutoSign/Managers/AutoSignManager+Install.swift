import Foundation
import GnoixPluginKit
import SwiftUI
import ZIPFoundation

@MainActor
extension AutoSignManager {
    // MARK: - 安装与重签外部第三方 IPA

    /// 多账号安全匹配：判定列表中已有应用是否与目标安装应用为同一实例，防止同名但不同账号/Team 的应用互相覆盖
    private func isSameManagedApp(
        _ existing: SideloadedApp,
        targetBundleID: String,
        appName: String,
        targetTeamID: String?,
        targetAppleID: String?,
        route: SigningRoute,
        isCloneWithOverride: Bool,
        isNewHostInstance: Bool
    ) -> Bool {
        if existing.bundleID.caseInsensitiveCompare(targetBundleID) == .orderedSame {
            return true
        }
        if isCloneWithOverride || isNewHostInstance {
            return false
        }
        guard existing.appName == appName, signingRoute(for: existing) == route else {
            return false
        }
        if route == .appleID {
            let existingTeam = authoritativeTeamID(for: existing) ?? ""
            let targetTeam = (targetTeamID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !existingTeam.isEmpty && !targetTeam.isEmpty &&
                existingTeam.caseInsensitiveCompare(targetTeam) != .orderedSame {
                return false
            }
            let existingEmail = (existing.signedAppleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let targetEmail = (targetAppleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !existingEmail.isEmpty && !targetEmail.isEmpty &&
                existingEmail.caseInsensitiveCompare(targetEmail) != .orderedSame {
                return false
            }
        }
        return true
    }

    /// 参考 SideStore 的扩展处理交互：
    /// 先用系统原生弹窗提供「保留扩展（使用主描述文件）/ 选择要保留的扩展 / 移除全部扩展 / 取消」，
    /// 只有用户主动点「选择要保留的扩展」时才进入详细勾选页，避免每次安装都先弹一整页列表。
    /// 返回值: 选中的扩展文件名集合（空集合 = 移除全部扩展）, nil = 用户取消安装
    private enum ExtensionPromptAction {
        case keepAll
        case removeAll
        case choose
        case cancel
    }

    private func promptKeepExtensionsChoice(
        appName: String,
        extensions: [String],
        isFreeAppleID: Bool,
        disabledExtensions: [(name: String, badge: String, reason: String)] = []
    ) async -> Set<String>? {
        let action: ExtensionPromptAction = await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                guard let topVC = self.topViewControllerForPresenting() else {
                    // 无可见界面（后台路径）沿用自动移除策略，避免静默塞入额外扩展。
                    continuation.resume(returning: .removeAll)
                    return
                }
                let message: String = {
                    var lines: [String] = []
                    if extensions.isEmpty {
                        lines.append("《\(appName)》包含 \(disabledExtensions.count) 个扩展组件，但当前签名通道无法保留，将继续安装并自动移除。")
                    } else {
                        let channelNote = isFreeAppleID ? "将复用主应用描述文件（共享 App ID 名额，不额外消耗每周配额）" : "将复用主应用描述文件"
                        lines.append("《\(appName)》包含 \(extensions.count) 个扩展组件。保留扩展\(channelNote)；移除后小组件、分享、通知等扩展功能将不可用。")
                        if !disabledExtensions.isEmpty {
                            lines.append("另有 \(disabledExtensions.count) 个不兼容扩展会在继续安装时自动跳过。")
                        }
                    }
                    return lines.joined(separator: "\n\n")
                }()

                let alert = UIAlertController(title: "应用包含扩展组件", message: message, preferredStyle: .alert)
                var didResume = false
                let finish: (ExtensionPromptAction) -> Void = { result in
                    guard !didResume else { return }
                    didResume = true
                    continuation.resume(returning: result)
                }
                if extensions.isEmpty {
                    alert.addAction(UIAlertAction(title: "移除不兼容扩展并继续安装", style: .destructive) { _ in
                        finish(.removeAll)
                    })
                } else {
                    alert.addAction(UIAlertAction(title: "保留扩展（使用主描述文件）", style: .default) { _ in
                        finish(.keepAll)
                    })
                    alert.addAction(UIAlertAction(title: "选择要保留的扩展…", style: .default) { _ in
                        finish(.choose)
                    })
                    alert.addAction(UIAlertAction(title: "移除全部扩展", style: .destructive) { _ in
                        finish(.removeAll)
                    })
                }
                alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                    finish(.cancel)
                })
                @MainActor
                func presentAlertSafely(attempt: Int) {
                    guard let vc = self.topViewControllerForPresenting() else {
                        if attempt < 10 {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                MainActor.assumeIsolated { presentAlertSafely(attempt: attempt + 1) }
                            }
                        } else {
                            finish(extensions.isEmpty ? .removeAll : .keepAll)
                        }
                        return
                    }
                    if vc.isBeingDismissed || vc.isBeingPresented || vc.presentedViewController != nil {
                        if attempt < 10 {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                MainActor.assumeIsolated { presentAlertSafely(attempt: attempt + 1) }
                            }
                        } else {
                            finish(extensions.isEmpty ? .removeAll : .keepAll)
                        }
                        return
                    }
                    vc.present(alert, animated: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        MainActor.assumeIsolated {
                            if !didResume && alert.presentingViewController == nil {
                                NSLog("[AutoSignManager] ⚠️ 扩展选择弹窗未能成功呈现，自动回退默认选项以防卡死")
                                finish(extensions.isEmpty ? .removeAll : .keepAll)
                            }
                        }
                    }
                }
                MainActor.assumeIsolated { presentAlertSafely(attempt: 0) }
            }
        }

        switch action {
        case .cancel:
            return nil
        case .removeAll:
            return Set<String>()
        case .keepAll:
            return Set(extensions)
        case .choose:
            return await presentExtensionSelectionSheet(appName: appName, extensions: extensions, disabledExtensions: disabledExtensions)
        }
    }

    /// 「选择要保留的扩展」详细勾选页：仅在用户主动选择时展示。
    private func presentExtensionSelectionSheet(
        appName: String,
        extensions: [String],
        disabledExtensions: [(name: String, badge: String, reason: String)]
    ) async -> Set<String>? {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                guard let topVC = self.topViewControllerForPresenting() else {
                    continuation.resume(returning: Set(extensions))
                    return
                }
                var didResume = false
                let resumeOnce: (Set<String>?) -> Void = { result in
                    guard !didResume else { return }
                    didResume = true
                    continuation.resume(returning: result)
                }
                var hostingVC: UIHostingController<GnoixExtensionSelectionSheet>?
                let sheet = GnoixExtensionSelectionSheet(
                    appName: appName,
                    extensions: extensions,
                    disabledExtensions: disabledExtensions,
                    onConfirm: { selected in
                        hostingVC?.dismiss(animated: true) {
                            resumeOnce(selected)
                        }
                    },
                    onCancel: {
                        hostingVC?.dismiss(animated: true) {
                            resumeOnce(nil)
                        }
                    }
                )
                let vc = UIHostingController(rootView: sheet)
                vc.modalPresentationStyle = .pageSheet
                if let sheetCtrl = vc.sheetPresentationController {
                    sheetCtrl.detents = [.medium(), .large()]
                    sheetCtrl.prefersGrabberVisible = true
                }
                vc.isModalInPresentation = true
                hostingVC = vc
                topVC.present(vc, animated: true)
            }
        }
    }

    public func installExternalIPA(
        url: URL,
        targetBundleIDOverride: String? = nil,
        keepExtensionsOverride: Bool? = nil,
        signingRouteOverride: SigningRoute? = nil,
        appleIDOverride: String? = nil,
        certReuseContextOverride: CertReuseRetryContext? = nil
    ) async -> (success: Bool, signedURL: URL?, message: String) {
        guard !isProcessing else {
            return (false, nil, "当前有任务正在执行，请稍候...")
        }

        // 双签名通道：显式参数 > 安装弹窗本次选择 > 配置默认偏好 > 自动（有 P12 优先 P12，否则 Apple ID）
        let routeResolution = resolveInstallSigningRoute(explicitOverride: signingRouteOverride)
        guard let resolvedRoute = routeResolution.route else {
            self.pendingInstallAppleID = nil
            let err = routeResolution.error ?? "尚未配置可用的签名方式"
            statusMessage = err
            logSigning(">>> ❌ \(err)")
            return (false, nil, err)
        }
        logSigning(">>> 本次签名通道: \(resolvedRoute.title)")

        // 消费安装弹窗中仅针对本次安装选中的 Apple ID（绝不改动当前页面选中账号）
        let requestedAppleID: String? = {
            let pending = self.pendingInstallAppleID?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.pendingInstallAppleID = nil
            if let explicit = appleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            return (pending?.isEmpty == false) ? pending : nil
        }()

        var scopedAccountSnapshot: ScopedAppleAccountSnapshot? = nil
        if resolvedRoute == .appleID,
           let targetEmail = requestedAppleID,
           targetEmail.caseInsensitiveCompare(config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame {
            guard let snap = beginScopedAppleAccount(email: targetEmail) else {
                let err = "无法切换至所选签名账号 \(targetEmail)，已中止安装。"
                statusMessage = err
                logSigning(">>> ❌ \(err)")
                return (false, nil, err)
            }
            scopedAccountSnapshot = snap
            logSigning(">>> 👤 本次安装使用账号: \(targetEmail)（不改变当前页面选中账号）")
        }
        defer {
            if let scopedAccountSnapshot {
                restoreScopedAccountSnapshot(scopedAccountSnapshot)
            }
        }

        // 恰时 Team 选择：仅 Apple ID 7 天签名通道需要，多 Team 且无记忆/无历史时先引导用户选定签名 Team
        if resolvedRoute == .appleID && isLoggedInApple {
            guard await ensureTeamSelectionForInteractiveUse() else {
                return (false, nil, "已取消签名 Team 选择，未执行安装")
            }
        }

        let capturedInstallSettings = self.pendingInstallSettings
        self.pendingInstallSettings = nil
        let isExportOnly = capturedInstallSettings?.exportOnlyWithoutInstall == true
        defer {
            capturedInstallSettings?.cleanupStagedTweaks()
        }

        let effectiveBundleIDOverride: String? = {
            if let explicit = targetBundleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            if let pending = self.pendingTargetBundleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !pending.isEmpty {
                return pending
            }
            if let fromSettings = capturedInstallSettings?.trimmedBundleID {
                return fromSettings
            }
            return nil
        }()
        self.pendingTargetBundleIDOverride = nil
        let capturedDisplayName: String? = {
            let raw = self.pendingInstallDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.pendingInstallDisplayName = nil
            if let raw, !raw.isEmpty { return raw }
            return capturedInstallSettings?.trimmedDisplayName
        }()

        let operationStart = Date()
        isProcessing = true
        signingCompletedSuccessfully = false
        lastSignedPackageURL = nil
        lastSignedApp = nil
        currentSigningAppName = url.lastPathComponent
        signingLogs = [">>> [Gnoix Signer] 正在初始化签名引擎..."]
        progress = 0.08

        // 核心前置门禁：Apple ID 7 天签名安装（非仅导出）必须已具备设备配对文件与可用通道；独立 P12 证书走本地 OTA 无需回环
        if resolvedRoute == .appleID && !isExportOnly {
            guard let pairing = pairingFile, pairing.hasValidCredentials else {
                isProcessing = false
                progress = 0.0
                let msg = "未导入设备配对文件，请前往「容器 → 设置 → 设备配对凭证」导入后再使用 Apple ID 7 天签名安装。"
                statusMessage = msg
                logSigning(">>> ❌ \(msg)")
                return (false, nil, msg)
            }
            let channel = LoopbackVPNManager.shared.assessInstallChannel(for: pairing)
            if !channel.ready {
                isProcessing = false
                progress = 0.0
                statusMessage = channel.message
                logSigning(">>> ❌ \(channel.message)")
                return (false, nil, channel.message)
            }
        }

        statusMessage = "正在读取与解析导入的 IPA 安装包..."
        logSigning(">>> 准备分析任务: \(url.lastPathComponent)")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int64 {
            let mb = Double(size) / (1024.0 * 1024.0)
            logSigning(">>> 源文件大小: \(String(format: "%.1f", mb)) MB")
        }
        try? await Task.sleep(nanoseconds: 60_000_000)

        // 区分通道：仅免费 Apple ID (ID 签) 模式需要回环 VPN；1 年独立证书彻底免去 VPN
        progress = 0.12
        statusMessage = "正在解析 \(url.lastPathComponent) 架构与配置..."
        logSigning(">>> 正在快速检查 IPA 架构与元数据...")
        try? await Task.sleep(nanoseconds: 60_000_000)

        var capturedKeepExtensions: Bool? = keepExtensionsOverride

        do {
            // A. 毫秒级提取元数据
            let metadata = try IPAParserService.shared.inspectIPA(at: url)
            let effectiveAppName: String = {
                if let capturedDisplayName, !capturedDisplayName.isEmpty { return capturedDisplayName }
                return metadata.appName
            }()
            let displayNameOverride: String? = effectiveAppName == metadata.appName ? nil : effectiveAppName
            currentSigningAppName = effectiveAppName
            let hostBundleID = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
            let cleanHostID = IPAParserService.stripAllTeamIDSuffixes(from: hostBundleID).lowercased()
            let cleanTargetID = IPAParserService.stripAllTeamIDSuffixes(from: metadata.bundleID).lowercased()
            let isCloneWithOverride = (effectiveBundleIDOverride?.isEmpty == false)
            let isTargetHostApp = !isCloneWithOverride && IPAParserService.isHostApplication(bundleID: metadata.bundleID, appName: metadata.appName)
            if isTargetHostApp {
                await HostUpdatePreparation.prepareForHostUpdate(stopVPN: false)
            }
            logSigning(">>> 读取成功: 《\(effectiveAppName)》 (BundleID: \(metadata.bundleID), 版本: \(metadata.version), 宿主覆盖: \(isTargetHostApp ? "是" : "否")\(isCloneWithOverride ? ", 指定/复用 Bundle ID: \(effectiveBundleIDOverride!)" : ""))")

            // A.1 识别 IPA 是否包含 PlugIns / Extensions 扩展组件：
            // 新策略：默认保留全部可与宿主共用主描述文件的扩展；弹窗只提供「保留全部 / 移除全部」两个选项；
            // 不能与宿主共用的扩展（VPN Packet Tunnel、Extensions/ 目录扩展等）单独列表展示并自动跳过。
            let extensionDetails = IPAParserService.shared.inspectExtensionDetailsInIPA(at: url)
            let rawDetectedExtensions = extensionDetails.map(\.name)
            let detailByName = Dictionary(uniqueKeysWithValues: extensionDetails.map { ($0.name, $0) })
            let isVPNPacketTunnelExt: (String) -> Bool = { ext in
                let base = ext.lowercased().replacingOccurrences(of: ".appex", with: "")
                if base == "gnoixloopbacktunnel" || base == "gnoixproxytunnel" {
                    return true
                }
                if detailByName[ext]?.extensionPoint == "com.apple.networkextension.packet-tunnel" {
                    return true
                }
                return base.contains("vpn") || base.contains("packet-tunnel") || base.contains("loopback")
            }
            let customProvMeta: SigningEngine.ProvisionProfileMetadata? = {
                guard resolvedRoute == .customCertificate,
                      let creds = SigningEngine.shared.getActiveCustomSigningCredentialsData() else { return nil }
                return SigningEngine.parseProvisionMetadata(from: creds.provisionData)
            }()
            let customProxyProvMeta: SigningEngine.ProvisionProfileMetadata? = {
                guard resolvedRoute == .customCertificate,
                      let data = SigningEngine.shared.getCustomProxyExtensionProvisionData() else { return nil }
                return SigningEngine.parseProvisionMetadata(from: data)
            }()
            func hostHasCompatibleVPNExtProfile(for extName: String) -> Bool {
                guard isTargetHostApp, let meta = customProvMeta else { return false }
                guard let extURL = Bundle.main.builtInPlugInsURL?.appendingPathComponent("\(extName)/embedded.mobileprovision"),
                      let extData = try? Data(contentsOf: extURL),
                      let extMeta = SigningEngine.parseProvisionMetadata(from: extData) else {
                    return false
                }
                if let exp = extMeta.expirationDate, exp <= Date() { return false }
                let sameTeam = meta.teamID.isEmpty || extMeta.teamID.isEmpty || meta.teamID == extMeta.teamID
                return sameTeam && extMeta.hasVPN
            }
            func canKeepVPNExtension(named extName: String) -> Bool {
                if resolvedRoute == .appleID { return false }
                if customProvMeta?.hasVPN == true { return true }
                let isProxyExt = extName.caseInsensitiveCompare("GnoixProxyTunnel.appex") == .orderedSame
                if isProxyExt && customProxyProvMeta?.hasVPN == true { return true }
                return hostHasCompatibleVPNExtProfile(for: extName)
            }

            var detectedExtensions: [String] = []
            var disabledExtensionsForSheet: [(name: String, badge: String, reason: String)] = []
            for detail in extensionDetails {
                let ext = detail.name
                if detail.container == "Extensions" {
                    disabledExtensionsForSheet.append((
                        name: ext,
                        badge: "Extensions 目录扩展",
                        reason: "该目录下的扩展（如 Watch 扩展）无法与宿主共用主描述文件，将自动跳过"
                    ))
                    continue
                }
                if isVPNPacketTunnelExt(ext) && !canKeepVPNExtension(named: ext) {
                    let isProxy = ext.lowercased().contains("proxy")
                    let badge: String
                    let reason: String
                    if resolvedRoute == .appleID {
                        badge = isProxy ? "内置代理 VPN 扩展 · 仅支持 P12" : "VPN 扩展 · 仅支持 P12"
                        reason = "Apple ID 7 天免费签名通道不支持 VPN（Network Extension），已自动跳过以保证正常安装"
                    } else {
                        badge = "VPN 扩展"
                        reason = "当前 P12 描述文件不含 VPN（Network Extension）权限，无法签入该扩展，已自动跳过"
                    }
                    disabledExtensionsForSheet.append((name: ext, badge: badge, reason: reason))
                    continue
                }
                detectedExtensions.append(ext)
            }
            let resolvedKeepExtensions: Bool
            let resolvedAllowedExtensionNames: Set<String>?
            if let explicit = keepExtensionsOverride {
                resolvedKeepExtensions = explicit
                resolvedAllowedExtensionNames = explicit ? Set(detectedExtensions) : Set<String>()
            } else if let mode = capturedInstallSettings?.extensionMode, mode != .automatic {
                switch mode {
                case .keepAllCompatible:
                    resolvedKeepExtensions = !detectedExtensions.isEmpty
                    resolvedAllowedExtensionNames = Set(detectedExtensions)
                    logSigning(">>> ✅ 按安装设置：保留全部兼容扩展 (\(detectedExtensions.count) 个)")
                case .removeAll:
                    resolvedKeepExtensions = false
                    resolvedAllowedExtensionNames = Set<String>()
                    logSigning(">>> 🧹 按安装设置：移除全部扩展仅签主应用")
                case .custom(let names):
                    let kept = names.intersection(Set(detectedExtensions))
                    resolvedAllowedExtensionNames = kept
                    resolvedKeepExtensions = !kept.isEmpty
                    logSigning(">>> 🧩 按安装设置：保留指定扩展 \(kept.count)/\(detectedExtensions.count) 个")
                case .automatic:
                    resolvedKeepExtensions = false
                    resolvedAllowedExtensionNames = nil
                }
            } else if !rawDetectedExtensions.isEmpty {
                logSigning(">>> 🔍 检测到 IPA 包含 \(rawDetectedExtensions.count) 个扩展，可共用 \(detectedExtensions.count) 个，自动跳过 \(disabledExtensionsForSheet.count) 个")
                statusMessage = "检测到 \(detectedExtensions.count) 个扩展组件，等待选择保留或移除..."
                guard let selectedSet = await promptKeepExtensionsChoice(
                    appName: effectiveAppName,
                    extensions: detectedExtensions,
                    isFreeAppleID: resolvedRoute == .appleID,
                    disabledExtensions: disabledExtensionsForSheet
                ) else {
                    isProcessing = false
                    progress = 0.0
                    statusMessage = "已取消安装"
                    logSigning(">>> ℹ️ 用户取消了《\(effectiveAppName)》的安装")
                    return (false, nil, "已取消安装")
                }
                let kept = selectedSet.intersection(Set(detectedExtensions))
                resolvedAllowedExtensionNames = kept
                resolvedKeepExtensions = !kept.isEmpty
                if kept.isEmpty {
                    logSigning(">>> 🧹 用户选择：移除全部扩展仅签主应用")
                } else {
                    let sortedNames = detectedExtensions.filter { kept.contains($0) }.joined(separator: ", ")
                    logSigning(">>> ✅ 用户选择：保留全部 \(kept.count)/\(detectedExtensions.count) 个扩展并签名 (\(sortedNames))")
                }
            } else {
                resolvedKeepExtensions = false
                resolvedAllowedExtensionNames = nil
            }
            capturedKeepExtensions = resolvedKeepExtensions
            try? await Task.sleep(nanoseconds: 80_000_000)

            // 自动适配 3 应用限制：不再前端硬拦截，交由系统 installd 实裁（兼容付费账号与 3 App Bypass）
            let existingIdx = sideloadedApps.firstIndex(where: {
                if let overrideID = effectiveBundleIDOverride, !overrideID.isEmpty {
                    let normOverride = IPAParserService.normalizeBundleIdentifier(overrideID, specificTeamID: currentEffectiveTeamID)
                    let normItem = IPAParserService.normalizeBundleIdentifier($0.bundleID, specificTeamID: currentEffectiveTeamID)
                    return $0.bundleID.caseInsensitiveCompare(overrideID) == .orderedSame || (!normOverride.isEmpty && normOverride == normItem)
                }
                return isSameManagedApp(
                    $0,
                    targetBundleID: metadata.bundleID,
                    appName: effectiveAppName,
                    targetTeamID: currentEffectiveTeamID,
                    targetAppleID: config.appleID,
                    route: resolvedRoute,
                    isCloneWithOverride: isCloneWithOverride,
                    isNewHostInstance: false
                )
            })
            let activeNonBootstrapCount = (isCloneWithOverride
                ? sideloadedApps.filter { !$0.isHostApp }
                : sideloadedApps).filter { !$0.isInactive && signingRoute(for: $0) == .appleID }.count
            // 宿主若为非规范 Bundle ID，重签/更新后将作为独立新应用安装至主屏幕，占用新槽位
            let isHostNonStandardNewInstall = isTargetHostApp && GnoixHostIdentity.isNonStandardIDForNewInstall
            let resolvedHostBundleIDOverride: String? = effectiveBundleIDOverride
                ?? (isHostNonStandardNewInstall && resolvedRoute == .appleID ? GnoixHostIdentity.canonicalBundleID : nil)
            let willConsumeNewSlot = (!isTargetHostApp && existingIdx == nil && !isCloneWithOverride) || isHostNonStandardNewInstall
            if !isThreeAppLimitBypassed && resolvedRoute == .appleID && willConsumeNewSlot && activeNonBootstrapCount >= 3 {
                if isAutoThreeAppBypassAvailable {
                    logSigning(">>> 🔓 当前已有 \(activeNonBootstrapCount) 个活跃 Apple ID 应用；若系统 installd 返回 3 应用上限，将自动执行 3 App 突破并重试安装...")
                } else {
                    logSigning(">>> ℹ️ 当前已有 \(activeNonBootstrapCount) 个活跃 Apple ID 应用，若未开启 3 应用突破或非付费账号，系统 installd 可能会拒绝安装；正在继续尝试...")
                }
            }

            var packageToInstall = url
            var finalBundleID = effectiveBundleIDOverride ?? (isTargetHostApp ? hostBundleID : metadata.bundleID)
            var removedExtensionsByProfile: [(name: String, reason: String)] = []

            // 🛡️ 核心防覆盖安全防火墙（必须在 B 阶段签名前执行，确保包内 Info.plist 与签名身份一致）
            if !isTargetHostApp && (finalBundleID.caseInsensitiveCompare(hostBundleID) == .orderedSame || cleanTargetID == cleanHostID) {
                let randomSuffix = String(UUID().uuidString.prefix(4)).lowercased()
                finalBundleID = "\(metadata.bundleID).\(randomSuffix)"
                logSigning(">>> 🛡️ 防覆盖安全机制生效：第三方应用 Bundle ID 与宿主冲突，已安全隔离重定向为: \(finalBundleID)")
            }

            // 永久备份原始 IPA 文件到 Application Support/AutoSignIPAs，保证后续一键续签永久可用
            let persistentDir = getPersistentIPADirectory()
            let cleanName = effectiveAppName.replacingOccurrences(of: " ", with: "_")
            let backupIPAURL = persistentDir.appendingPathComponent("\(cleanName).ipa")
            if url.standardizedFileURL != backupIPAURL.standardizedFileURL {
                try? FileManager.default.removeItem(at: backupIPAURL)
                try? FileManager.default.copyItem(at: url, to: backupIPAURL)
            }
            var persistentIPAPath: String = backupIPAURL.path
            logSigning(">>> 正在同步持久化归档至本地沙盒...")
            try? await Task.sleep(nanoseconds: 60_000_000)

            // B. 签名与描述文件注入 (若导入了独立 P12 证书，绝对优先使用独立证书签名)
            let shouldUseAppleID = resolvedRoute == .appleID

            if shouldUseAppleID {
                if config.appleID.isEmpty {
                    let savedID = SigningBackendRegistry.shared.current.getSavedAppleID()
                        ?? SecureStore.value(for: "gnoix_apple_id")
                        ?? SecureStore.value(for: "wftv_apple_id")
                        ?? ""
                    if !savedID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        config.appleID = savedID.trimmingCharacters(in: .whitespacesAndNewlines)
                        saveConfig()
                    }
                }
                let hasSavedSession = SigningBackendRegistry.shared.current.hasSavedSession(appleID: config.appleID)
                let hasPassword = !(SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? applePassword).isEmpty

                guard (isLoggedInApple || hasSavedSession || hasPassword) && !config.appleID.isEmpty else {
                    let noIDMsg = "请先前往「容器 → 设置」登录 Apple ID。"
                    self.statusMessage = noIDMsg
                    self.isProcessing = false
                    logSigning(">>> ❌ \(noIDMsg)")
                    return (false, nil, noIDMsg)
                }

                if !isLoggedInApple && hasSavedSession {
                    isLoggedInApple = true
                    UserDefaults.standard.set(true, forKey: isLoggedInAppleKey)
                }

                progress = 0.35
                statusMessage = "正在通过 Apple ID (7天) 为《\(effectiveAppName)》签名..."
                var signedAppURL: URL!
                var signedIPAURL: URL!

                let hasStoredToken = AppleAuthService.shared.getStoredSessionToken() != nil
                let hasBundleMutations = capturedInstallSettings?.hasBundleMutations == true
                let preferOfficialChannel = isCloneWithOverride || isHostNonStandardNewInstall || (resolvedHostBundleIDOverride != nil) || hasStoredToken || isLoggedInApple || hasBundleMutations

                if preferOfficialChannel {
                    do {
                        self.logSigning(">>> 正在通过 Apple 官方原生开发者协议通道 (AppleAuthService + ZSign) 签名...")
                        (signedAppURL, signedIPAURL) = try await self.signIPAWithOfficialChannel(
                            ipaURL: url,
                            appName: effectiveAppName,
                            originalBundleID: resolvedHostBundleIDOverride ?? (isTargetHostApp ? hostBundleID : metadata.bundleID),
                            targetBundleIDOverride: resolvedHostBundleIDOverride,
                            keepExtensions: resolvedKeepExtensions,
                            allowedExtensionNames: resolvedAllowedExtensionNames,
                            displayNameOverride: displayNameOverride,
                            installSettings: capturedInstallSettings
                        )
                        self.logSigning(">>> 🎉 Apple 官方通道签名成功！")
                    } catch {
                        let errStr = error.localizedDescription
                        var fallbackSuccess = false
                        if errStr.contains("7460") || errStr.contains("Maximum number of certificates") {
                            // 安全策略：7460 时绝不自动吊销云端证书，避免连带让其它设备/已装应用正在使用的 7 天签名失效
                            self.logSigning(">>> ⚠️ 检测到 7460 证书配额上限：已按安全策略停止自动吊销云端证书")
                            throw Self.certificateQuotaExceededError()
                        } else if errStr.contains("8210") || errStr.contains("no current certificates") {
                            self.logSigning(">>> ⚠️ 检测到 Apple 服务端证书失效 (8210: no current certificates)")
                            self.logSigning(">>> 💡 正在自动向 Apple 强制申请签发全新开发证书并重试...")
                            self.statusMessage = "正在自动向 Apple 强制签发全新开发证书..."
                            _ = try? await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(
                                password: GnoixContainerManager.getOrCreateRandomJITLessPassword(),
                                anisetteServerURL: self.config.anisetteServerURL,
                                forceRefresh: true
                            )
                            if let res = try? await self.signIPAWithOfficialChannel(
                                ipaURL: url,
                                appName: effectiveAppName,
                                originalBundleID: resolvedHostBundleIDOverride ?? (isTargetHostApp ? hostBundleID : metadata.bundleID),
                                targetBundleIDOverride: resolvedHostBundleIDOverride,
                                keepExtensions: resolvedKeepExtensions,
                                allowedExtensionNames: resolvedAllowedExtensionNames,
                                displayNameOverride: displayNameOverride,
                                installSettings: capturedInstallSettings
                            ) {
                                (signedAppURL, signedIPAURL) = res
                                fallbackSuccess = true
                            }
                        }

                        if !fallbackSuccess {
                            let isSessionOrRateLimit = errStr.contains("1100") || errStr.contains("session has expired") || errStr.contains("503") || errStr.contains("Temporarily Unavailable")
                            if !SigningBackendRegistry.shared.isUsingOfficialBackend && !isCloneWithOverride && !isHostNonStandardNewInstall && resolvedHostBundleIDOverride == nil && !isSessionOrRateLimit && !self.config.anisetteServerURL.isEmpty {
                                self.logSigning(">>> ⚠️ Apple 官方通道签名未完成: \(errStr)")
                                self.logSigning(">>> 🔄 正在尝试备用 SideSigner 通道...")
                                (signedAppURL, signedIPAURL) = try await SigningBackendRegistry.shared.current.signIPA(
                                    ipaURL: url,
                                    pairingFile: pairingFile,
                                    appName: effectiveAppName,
                                    keepExtensions: resolvedKeepExtensions,
                                    allowedExtensionNames: resolvedAllowedExtensionNames,
                                    displayNameOverride: displayNameOverride
                                )
                            } else {
                                throw error
                            }
                        }
                    }
                } else if !config.anisetteServerURL.isEmpty {
                    do {
                        (signedAppURL, signedIPAURL) = try await SigningBackendRegistry.shared.current.signIPA(
                            ipaURL: url,
                            pairingFile: pairingFile,
                            appName: effectiveAppName,
                            keepExtensions: resolvedKeepExtensions,
                            allowedExtensionNames: resolvedAllowedExtensionNames,
                            displayNameOverride: displayNameOverride
                        )
                    } catch {
                        let errStr = error.localizedDescription
                        let fallbackSuccess = false
                        if errStr.contains("7460") || errStr.contains("Maximum number of certificates") {
                            self.logSigning(">>> ⚠️ 检测到 7460 证书配额上限：已按安全策略停止自动吊销云端证书")
                            throw Self.certificateQuotaExceededError()
                        }

                        if !fallbackSuccess {
                            self.logSigning(">>> ⚠️ SideSigner 通道不可用: \(errStr)")
                            self.logSigning(">>> 🔄 正在自动无缝切换至 Apple 官方原生开发者协议通道 (AppleAuthService + ZSign)...")
                            self.statusMessage = "正在切换至 Apple 官方开发者通道进行签名..."
                            do {
                                (signedAppURL, signedIPAURL) = try await self.signIPAWithOfficialChannel(
                                    ipaURL: url,
                                    appName: effectiveAppName,
                                    originalBundleID: metadata.bundleID,
                                    keepExtensions: resolvedKeepExtensions,
                                    allowedExtensionNames: resolvedAllowedExtensionNames,
                                    displayNameOverride: displayNameOverride
                                )
                                self.logSigning(">>> 🎉 Apple 官方通道签名成功！")
                            } catch let officialErr {
                                self.logSigning(">>> ❌ Apple 官方开发者通道签名亦发生异常: \(officialErr.localizedDescription)")
                                throw officialErr
                            }
                        }
                    }
                }

                persistentIPAPath = signedIPAURL.path

                // 从签名后的 Info.plist 提取真实的 Bundle ID
                if let plistData = try? Data(contentsOf: signedAppURL.appendingPathComponent("Info.plist")),
                   let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
                   let realID = plist["CFBundleIdentifier"] as? String, !realID.isEmpty {
                    finalBundleID = realID
                    logSigning(">>> [ID签] 签名完成，分配 Bundle ID: \(finalBundleID)")
                }

                // packageToInstall 优先指向重新打包完成的完整已签名 .ipa 文件 (保留全部 Unix 权限与符号链接)
                packageToInstall = signedIPAURL

                // 记录签名的 IPA 文件供管理与导出（严格按 Bundle ID 匹配，防止同名跨账号覆盖）
                if let idx = sideloadedApps.firstIndex(where: { $0.bundleID.caseInsensitiveCompare(finalBundleID) == .orderedSame }) {
                    sideloadedApps[idx].localIPAPath = signedIPAURL.path
                }
            } else if resolvedRoute == .customCertificate, let creds = SigningEngine.shared.getActiveCustomSigningCredentialsData() {
                let customData = creds.provisionData
                logSigning(">>> 识别到用户导入的独立 P12 证书，启动端内重签名引擎...")
                let cert = SigningEngine.shared.inspectCurrentAppCertificate()
                logSigning(">>> 证书主体: \(cert.certificateName)")
                logSigning(">>> 团队标识: \(cert.teamName ?? cert.teamID) (剩余 \(cert.daysRemaining) 天)")
                let isGnoixHostUpdate = isTargetHostApp
                if let overrideID = effectiveBundleIDOverride, !overrideID.isEmpty {
                    finalBundleID = overrideID
                    logSigning(">>> 指定/复用 Bundle ID 安装: \(overrideID)")
                } else if isGnoixHostUpdate {
                    if SigningEngine.shared.isHostDistributionSigned {
                        finalBundleID = hostBundleID
                        logSigning(">>> Gnoix 分发宿主原位更新，沿用宿主 Bundle ID: \(hostBundleID)")
                    } else {
                        finalBundleID = metadata.bundleID
                        logSigning(">>> 当前宿主为 Apple ID 签名，P12 通道保留 Gnoix IPA 原生 Bundle ID: \(metadata.bundleID)")
                    }
                } else {
                    finalBundleID = metadata.bundleID
                    logSigning(">>> 保持应用原生独立 Bundle ID: \(metadata.bundleID)")
                }
                try? await Task.sleep(nanoseconds: 100_000_000)

                // P12 / 分发证书宿主更新：把 Documents/Plugins 源库里的已安装插件随新 IPA 一起内嵌重签，
                // 避免覆盖安装替换 Bundle 后插件框架丢失。
                let hostPluginsToEmbed: [(manifest: GnoixPluginManifest, directory: URL)] = {
                    guard isGnoixHostUpdate, SigningEngine.shared.isHostDistributionSigned else { return [] }
                    let loader = ModulePluginLoader.shared
                    let removeIDs = loader.pendingRemoveEmbeddedPluginIDs
                    return loader.stagedExternalPlugins().filter { !removeIDs.contains($0.manifest.id) }
                }()
                if !hostPluginsToEmbed.isEmpty {
                    let names = hostPluginsToEmbed.map { "\($0.manifest.name) v\($0.manifest.version)" }.joined(separator: "、")
                    logSigning(">>> 🧩 检测到 \(hostPluginsToEmbed.count) 个已安装宿主插件，将在本次更新签名时自动内嵌保留: \(names)")
                }

                // P12 / 分发证书宿主更新：若用户已按需安装 VPN 扩展组件，且当前 P12 描述文件具备匹配的 VPN 权限，
                // 更新时自动把持久化的 GnoixProxyTunnel.appex 重新注入新 IPA，避免更新后 VPN 扩展消失。
                let hostExtensionsToEmbed: [URL] = {
                    guard isGnoixHostUpdate, SigningEngine.shared.isHostDistributionSigned,
                          let storedExt = ProxyVPNExtensionManager.shared.storedExtensionURL else { return [] }
                    var allowedTeams = Set<String>()
                    for team in [SigningEngine.parseProvisionMetadata(from: customData)?.teamID ?? "",
                                 SigningEngine.shared.getCurrentAppTeamIdentifier() ?? ""] {
                        let normalized = team.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                        if !normalized.isEmpty { allowedTeams.insert(normalized) }
                    }
                    let matched = ProxyVPNExtensionManager.compatibleProvisionData(
                        forExtensionBundleID: "\(finalBundleID).proxy",
                        allowedTeamIDs: allowedTeams,
                        candidates: [
                            SigningEngine.shared.getCustomProxyExtensionProvisionData(),
                            ProxyVPNExtensionManager.currentEmbeddedExtensionProvisionData(),
                            customData
                        ]
                    )
                    guard matched != nil else {
                        logSigning(">>> ⚠️ 检测到已保存的 VPN 扩展组件，但当前 P12 描述文件缺少匹配的 VPN 权限/App ID，更新时暂不自动内嵌")
                        return []
                    }
                    return [storedExt]
                }()
                if !hostExtensionsToEmbed.isEmpty {
                    logSigning(">>> 🛡️ 检测到已安装 VPN 扩展组件，将在本次更新签名时自动重新内嵌")
                }
                var effectiveAllowedExtensionNames = resolvedAllowedExtensionNames
                if !hostExtensionsToEmbed.isEmpty {
                    var names = effectiveAllowedExtensionNames ?? Set(detectedExtensions)
                    names.insert(ProxySharedConstants.extensionBundleName)
                    effectiveAllowedExtensionNames = names
                }
                let effectiveKeepExtensions = resolvedKeepExtensions || !hostExtensionsToEmbed.isEmpty

                let repackedURL = try IPAParserService.shared.repackageWithNewProvision(
                    ipaURL: url,
                    provisionData: customData,
                    targetBundleID: finalBundleID,
                    targetAppName: effectiveAppName,
                    keepExtensions: effectiveKeepExtensions,
                    allowedExtensionNames: effectiveAllowedExtensionNames,
                    reuseHostExtensionProfiles: isGnoixHostUpdate,
                    hostPluginsToEmbed: hostPluginsToEmbed,
                    hostExtensionsToEmbed: hostExtensionsToEmbed,
                    installSettings: capturedInstallSettings,
                    sharedTweaksDir: GnoixContainerManager.shared.sharedTweaksDirectory,
                    onExtensionsRemoved: { removed in
                        removedExtensionsByProfile = removed
                    },
                    progressHandler: { [weak self] stepMsg, p in
                        Task { @MainActor in
                            self?.statusMessage = stepMsg
                            self?.progress = 0.2 + p * 0.7
                            self?.logSigning(">>> [\(Int(p * 100))%] \(stepMsg)")
                        }
                    }
                )
                if !removedExtensionsByProfile.isEmpty {
                    for item in removedExtensionsByProfile {
                        logSigning(">>> ⚠️ 扩展被剥离: \(item.name)（\(item.reason)）")
                    }
                } else if effectiveKeepExtensions,
                          let vpnNames = effectiveAllowedExtensionNames?.filter(isVPNPacketTunnelExt), !vpnNames.isEmpty {
                    logSigning(">>> 🛡️ 已成功保留并签入内置 VPN 扩展: \(vpnNames.sorted().joined(separator: ", "))")
                }
                packageToInstall = repackedURL
                persistentIPAPath = repackedURL.path
                try? await Task.sleep(nanoseconds: 80_000_000)
            } else {
                let noCertMsg = "尚未配置签名方式，请前往「容器 → 设置」登录 Apple ID 或导入独立 P12 证书。"
                self.statusMessage = noCertMsg
                self.isProcessing = false
                logSigning(">>> ❌ \(noCertMsg)")
                return (false, nil, noCertMsg)
            }

            // 仅修改并导出已签名 IPA（不注册管理列表、不安装到桌面）
            if isExportOnly {
                signingCompletedSuccessfully = true
                lastSignedPackageURL = packageToInstall
                isProcessing = false
                progress = 1.0
                let exportMsg = "已按安装设置完成修改与签名，可直接导出分享 IPA"
                statusMessage = exportMsg
                logSigning(">>> 📦 \(exportMsg): \(packageToInstall.lastPathComponent)")
                return (true, packageToInstall, exportMsg)
            }

            // C. 加入管理列表 (保存应用真实图标)
            logSigning(">>> 注册应用元数据至已安装列表...")
            let iconData = metadata.iconImage?.pngData() ?? metadata.iconImage?.jpegData(compressionQuality: 0.85)
            let iconBase64 = iconData?.base64EncodedString()

            // 真实有效到期时间：独立 P12 用证书/描述文件真实到期时间；Apple ID 7 天签名固定按 7 天记录
            let customCertInfo = resolvedRoute == .customCertificate ? SigningEngine.shared.getCustomCertificateInfo() : nil
            let realExpirationDate: Date = {
                if resolvedRoute == .customCertificate {
                    if let certExp = customCertInfo?.expirationDate ?? self.certInfo.expirationDate {
                        return certExp
                    }
                    return Date().addingTimeInterval(365 * 86400)
                }
                return Date().addingTimeInterval(7 * 86400)
            }()
            let resolvedNewTeamID: String? = resolvedRoute == .appleID
                ? (IPAParserService.extractEmbeddedTeamID(from: finalBundleID) ?? currentEffectiveTeamID)
                : nil
            let signedCertFingerprint: String? = {
                if resolvedRoute == .customCertificate {
                    return customCertInfo?.fingerprint ?? certInfo.fingerprint
                }
                let sha = effectiveSigningCertSHA1(forEmail: config.appleID, teamID: resolvedNewTeamID)
                return sha.isEmpty ? nil : sha
            }()

            let isNewHostInstance = isTargetHostApp && finalBundleID.caseInsensitiveCompare(hostBundleID) != .orderedSame
            let recordedOriginalBundleID: String? = (isCloneWithOverride || isNewHostInstance || finalBundleID.caseInsensitiveCompare(metadata.bundleID) != .orderedSame)
                ? metadata.bundleID
                : nil

            let newApp = SideloadedApp(
                bundleID: finalBundleID,
                originalBundleID: recordedOriginalBundleID,
                appName: effectiveAppName,
                version: metadata.version,
                isHostApp: isTargetHostApp && !isNewHostInstance,
                isExternal: false,
                iconBase64: iconBase64,
                installedDate: Date(),
                expirationDate: realExpirationDate,
                localIPAPath: persistentIPAPath,
                signedCertSHA1: signedCertFingerprint,
                teamID: resolvedNewTeamID,
                signedAppleID: resolvedRoute == .appleID ? (config.appleID.isEmpty ? nil : config.appleID) : nil,
                needsReinstall: false
            )

            if let idx = sideloadedApps.firstIndex(where: {
                isSameManagedApp(
                    $0,
                    targetBundleID: finalBundleID,
                    appName: effectiveAppName,
                    targetTeamID: resolvedNewTeamID,
                    targetAppleID: newApp.signedAppleID,
                    route: resolvedRoute,
                    isCloneWithOverride: isCloneWithOverride,
                    isNewHostInstance: isNewHostInstance
                )
            }) {
                let oldBundleID = sideloadedApps[idx].bundleID
                if oldBundleID.caseInsensitiveCompare(finalBundleID) != .orderedSame {
                    forgetSigningRoute(forBundleID: oldBundleID)
                }
                sideloadedApps[idx] = newApp
            } else {
                sideloadedApps.append(newApp)
            }
            recordSigningRoute(resolvedRoute, forBundleID: finalBundleID)
            saveSideloadedApps()

            // D. 应用安装分流
            var installSuccessMessage = "🎉 《\(effectiveAppName)》签名成功！"

            if resolvedRoute == .customCertificate {
                // 🌟 独立 P12 证书通道：直接触发本地 OTA 直装
                progress = 0.95
                statusMessage = "正在拉起本地 OTA 直装..."
                logSigning(">>> 🎉 《\(effectiveAppName)》已完成独立证书签名！")
                logSigning(">>> 📦 安装包已生成: \(packageToInstall.lastPathComponent)")

                // 自动预热 OTA 安装服务器
                _ = OTAInstallerService.shared.ensureServersRunning()

                signingCompletedSuccessfully = true
                lastSignedPackageURL = packageToInstall
                lastSignedApp = newApp
                isProcessing = false
                if isTargetHostApp || finalBundleID.caseInsensitiveCompare(hostBundleID) == .orderedSame {
                    await HostUpdatePreparation.prepareForHostUpdate(stopVPN: true)
                    logSigning(">>> 🔌 宿主覆盖更新前环境清理完成（音频/多任务/VPN 已释放）")
                }
                installSuccessMessage = "🎉 《\(effectiveAppName)》已完成独立证书签名，正在拉起本地 OTA 直装..."
                logSigning(">>> 🚀 [本地 OTA 直装] 正在唤起系统安装弹窗，本应用将保持持续存活供系统下载，绝不主动自杀退出...")

                let otaResult = OTAInstallerService.shared.triggerLocalOTAInstall(
                    ipaURL: packageToInstall,
                    bundleID: finalBundleID,
                    appName: effectiveAppName,
                    appVersion: metadata.version
                )
                if otaResult.success {
                    logSigning(">>> 🚀 [本地 OTA 直装] 已成功向系统发起安装请求，请在桌面弹窗中确认【安装】！")
                } else {
                    logSigning(">>> ⚠️ [本地 OTA 直装] 自动拉起失败: \(otaResult.message)")
                }

                var finalMessage = otaResult.message
                if !removedExtensionsByProfile.isEmpty {
                    let removedSummary = removedExtensionsByProfile
                        .map { "• \($0.name)：\($0.reason)" }
                        .joined(separator: "\n")
                    finalMessage += "\n\n⚠️ 注意：以下扩展未能保留并被移除：\n\(removedSummary)"
                }
                return (true, packageToInstall, finalMessage)
            } else {
                // 🌟 免费 Apple ID (ID 签) 专属通道：需检测配对凭证与回环 VPN
                // 签名本身已经完成，优先保存产物引用以便控制台随时支持「导出已签名 IPA」或「重试写入桌面」
                lastSignedPackageURL = packageToInstall
                lastSignedApp = newApp
                signingCompletedSuccessfully = true
                logSigning(">>> [ID签] IPA 签名打包已完成，正在调用本地通道写入主屏幕...")
                if let pairing = pairingFile, pairing.hasValidCredentials {
                    progress = 0.70
                    statusMessage = "正在安装《\(effectiveAppName)》至主屏幕..."
                    if isTargetHostApp && !isNewHostInstance {
                        await HostUpdatePreparation.prepareForHostUpdate(stopVPN: true)
                    }

                    let targetIPAURL = packageToInstall
                    var installedSuccessfully = false
                    var lastInstallErrorDesc: String = "未知安装错误"
                    var didRunAutoThreeAppBypass = false

                    // 0. 安装前环境与配置自检 (排查配对文件、Bundle ID 与 VPN/代理网卡冲突)
                    let preflight = performInstallPreflightCheck(bundleID: finalBundleID, pairing: pairing)
                    if let warn = preflight.warningMessage {
                        logSigning(">>> 💡 [安装前自检提示] \(warn)")
                    }
                    if !preflight.canProceed {
                        let errMsg = preflight.errorMessage ?? "安装前自检未通过"
                        logSigning(">>> ❌ [安装前自检受阻] \(errMsg)")
                        lastInstallErrorDesc = errMsg
                        installSuccessMessage = errMsg
                        isProcessing = false
                        progress = 0.0
                        statusMessage = errMsg
                        return (false, packageToInstall, errMsg)
                    }

                    for installAttempt in 0..<2 {
                        installedSuccessfully = false
                        lastInstallErrorDesc = "未知安装错误"
                        var attemptErrorTexts: [String] = []
                        // 🌟 iOS 17.0 ~ 17.3：CoreDeviceProxy 尚不存在，优先恢复 SideStore 官方 Minimuxer 通道
                        // （该通道在旧版本中已验证可用；minimuxer 内部会处理 lockdownd heartbeat 与 AFC/instproxy 细节）
                        let osVer = ProcessInfo.processInfo.operatingSystemVersion
                        let isPre174 = (osVer.majorVersion < 17) || (osVer.majorVersion == 17 && osVer.minorVersion < 4)
                        if !installedSuccessfully && isPre174 && pairing.hasLockdownCredentials && !CellularNetworkChecker.shared.isNoWiFi {
                            logSigning(">>> [桌面安装] 检测到 iOS \(osVer.majorVersion).\(osVer.minorVersion) Lockdown 配对，优先调用 Minimuxer 官方通道...")
                            do {
                                try await Task.detached(priority: .userInitiated) {
                                    try await MinimuxerService.shared.installApp(
                                        packageURL: targetIPAURL,
                                        bundleID: finalBundleID,
                                        pairingFile: pairing
                                    ) { [weak self] status, p in
                                        Task { @MainActor [weak self] in
                                            self?.statusMessage = status
                                            self?.progress = 0.70 + p * 0.30
                                        }
                                    }
                                }.value
                                installedSuccessfully = true
                                logSigning(">>> [桌面安装] 🎉 Minimuxer 通道安装成功！")
                            } catch {
                                let miniErr = error.localizedDescription
                                lastInstallErrorDesc = miniErr
                                attemptErrorTexts.append(miniErr)
                                NSLog("[AutoSignManager] Minimuxer 桌面安装失败: %@", miniErr)
                            }
                        }

                        // 原生 IDevice 隧道直装通道 (支持 iOS 17+ RemotePairing RSD 与传统 Lockdown)
                        if !installedSuccessfully && (pairing.hasRemotePairingCredentials || pairing.hasLockdownCredentials) {
                            logSigning(">>> [桌面安装] 正在通过原生 IDevice (CDTunnel / Lockdown) 通道直装写入桌面...")
                            do {
                                try await SideRemoteInstallerService.shared.installIPA(
                                    packageURL: targetIPAURL,
                                    bundleID: finalBundleID,
                                    pairingFile: pairing
                                ) { [weak self] status, p in
                                    Task { @MainActor [weak self] in
                                        self?.statusMessage = status
                                        self?.progress = 0.70 + p * 0.30
                                    }
                                }
                                installedSuccessfully = true
                                logSigning(">>> [桌面安装] 🎉 原生 IDevice 隧道安装成功！")
                            } catch {
                                let rsdErr = (error as? SideRemoteInstallerService.FFIError)?.description ?? error.localizedDescription
                                lastInstallErrorDesc = rsdErr
                                attemptErrorTexts.append(rsdErr)
                                if rsdErr.lowercased().contains("invalidhostid"),
                                   self.pairingFile?.hasRemotePairingCredentials != true {
                                    self.markPairingCredentialRejected()
                                }
                                NSLog("[AutoSignManager] IDevice 桌面安装失败: %@", rsdErr)
                            }
                        }

                        if installAttempt == 0, !installedSuccessfully {
                            let combinedErrorText = attemptErrorTexts.isEmpty
                                ? lastInstallErrorDesc
                                : attemptErrorTexts.joined(separator: "\n")
                            let autoRes = await attemptAutoThreeAppBypassIfNeeded(
                                errorText: combinedErrorText,
                                appName: effectiveAppName,
                                isFreeAppleIDRoute: resolvedRoute == .appleID
                            )
                            if autoRes.succeeded {
                                didRunAutoThreeAppBypass = true
                                progress = 0.70
                                statusMessage = "正在重试安装《\(effectiveAppName)》至主屏幕..."
                                continue
                            }
                            if autoRes.attempted, !autoRes.message.isEmpty {
                                lastInstallErrorDesc += "\n自动突破：\(autoRes.message)"
                            }
                        }
                        break
                    }

                    if installedSuccessfully {
                        notePairingAccepted()
                        signingCompletedSuccessfully = true
                        installSuccessMessage = "《\(effectiveAppName)》已安装到桌面，请返回主屏幕查看。" + (didRunAutoThreeAppBypass ? "\n\n⚠️ 本次安装已自动执行 3 App 突破；建议重启 Gnoix 以退出进程级沙盒逃逸状态。" : "")
                        cleanupSignedOutputAfterInstall(
                            signedIPAURL: packageToInstall,
                            appBundleID: finalBundleID,
                            isHostApp: isTargetHostApp,
                            backupIPAURL: isTargetHostApp ? nil : backupIPAURL
                        )
                    } else {
                        // 保持控制台打开且底部操作栏可用（不直接触发 showingAlert 顶掉 SigningConsoleCard），让用户可在控制台直接重试写入桌面或导出已签名 IPA
                        let friendlyInstallErr = formatFreeAppLimitErrorIfNeeded(lastInstallErrorDesc)
                        logSigning(">>> ❌ 写入桌面受阻：\n\(friendlyInstallErr)")
                        installSuccessMessage = "签名已完成，但写入桌面失败：\n\(friendlyInstallErr)\n\n可在控制台点击「写入桌面」重试，或点击「导出已签名 IPA」。"
                        isProcessing = false
                        progress = 0.0
                        statusMessage = installSuccessMessage
                        return (false, packageToInstall, installSuccessMessage)
                    }
                } else {
                    logSigning(">>> 💡 提示：IPA 签名已完成！尚未导入设备配对文件 (.mobiledevicepairing)，可点击下方【写入桌面】导入配对文件后安装，或点击【导出已签名 IPA】。")
                    installSuccessMessage = "签名已完成，但尚未导入设备配对文件，无法写入桌面。请先前往「容器 → 设置 → 设备配对凭证」导入。"
                    isProcessing = false
                    progress = 0.0
                    statusMessage = installSuccessMessage
                    return (false, packageToInstall, installSuccessMessage)
                }
            }

            isProcessing = false
            progress = 1.0
            statusMessage = installSuccessMessage

            if config.sendNotificationOnComplete {
                ShortcutsRouteHandler.shared.sendLocalNotification(
                    title: "应用已安装",
                    body: installSuccessMessage
                )
            }
            return (true, packageToInstall, installSuccessMessage)

        } catch AppleAuthService.AuthError.requiresTwoFactor {
            isProcessing = false
            progress = 0.0
            statusMessage = "Apple ID 已触发双重认证，请在弹窗中输入 6 位验证码"
            showingTwoFactorInput = true
            return (false, nil, "需要双重认证，请在弹窗中输入 6 位验证码")
        } catch {
            isProcessing = false
            progress = 0.0
            // 云端预检拦截（证书专题第 2 步）：本次安装期间发生过预检拦截时转入证书复用决策弹窗，
            // 不显示普通失败文案；决策完成（导入/吊销）后以原参数自动重试一次。
            // 注：拦截判定走 AppleAuthService 旁路记录的时间窗——官方通道的错误在内层 catch 里可能被
            // SideSigner 兜底错误覆盖，靠错误类型/文案识别并不可靠，故不依赖本次 catch 到的 error 本身。
            let retryContext = certReuseContextOverride ?? .installExternalIPA(
                url: url,
                stagedCopyURL: nil,
                targetBundleIDOverride: effectiveBundleIDOverride,
                keepExtensionsOverride: capturedKeepExtensions,
                signingRouteOverride: resolvedRoute,
                displayNameOverride: capturedDisplayName,
                appleIDOverride: requestedAppleID
            )
            if consumeCertReuseBlock(
                since: operationStart,
                context: retryContext,
                fallbackMessage: error.localizedDescription
            ) {
                let pausedMsg = "⏸ 已暂停安装：云端开发证书名额已满 (7460)，请在弹窗中选择撤销一张证书或导入同账号备份后自动继续。"
                statusMessage = pausedMsg
                logSigning(">>> ⏸ 证书获取被 7460 拦截，已转入单张证书撤销决策弹窗")
                return (false, nil, pausedMsg)
            }
            let failMsg = error.localizedDescription
            statusMessage = failMsg
            logSigning(">>> ❌ 签名发生异常: \(failMsg)")
            alertMessage = failMsg
            showingAlert = true
            return (false, nil, failMsg)
        }
    }

    /// 内部执行应用重签与向 SpringBoard 桌面安装流程
    public func performInstallAppToSpringboard(app: SideloadedApp, pairing: PairingFile, showAlertOnFailure: Bool = true, expectedTeamID: String? = nil) async -> (success: Bool, message: String) {
        let resolvedIPAURL: URL? = {
            if app.isHostApp || app.bundleID == (Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix") {
                return packageHostAppToIPA(forceRepackage: true)
            } else {
                return getAvailableIPAURL(for: app)
            }
        }()
        guard let ipaURL = resolvedIPAURL else {
            let msg = "找不到《\(app.appName)》的安装包，请重新导入 IPA"
            statusMessage = msg
            return (false, msg)
        }

        progress = 0.1
        statusMessage = "正在为《\(app.appName)》准备安装..."
        if app.isHostApp || app.bundleID == (Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix") {
            await HostUpdatePreparation.prepareForHostUpdate(stopVPN: false)
        }

        var packageToInstall = ipaURL
        var finalBundleID = app.bundleID
        // 本次是否刚用新描述文件完成重签：只有重签且安装都成功，才可刷新 7 天到期时间
        var didResignWithFreshProfile = false

        // 0. 安装前环境与配置自检
        let preflight = performInstallPreflightCheck(bundleID: finalBundleID, pairing: pairing)
        if let warn = preflight.warningMessage {
            NSLog("[AutoSignManager] 安装前自检提示: %@", warn)
        }
        if !preflight.canProceed {
            let errMsg = preflight.errorMessage ?? "安装前自检未通过"
            progress = 0.0
            statusMessage = errMsg
            if showAlertOnFailure {
                alertMessage = errMsg
                showingAlert = true
            }
            return (false, errMsg)
        }

        // 若有已保存的 Apple ID 凭证，重新进行真机签名以注入最新 7 天官方描述文件与证书
        // 仅该应用实际使用 Apple ID 签名通道时才走 ID 重签；P12 通道应用不被覆盖
        if signingRoute(for: app) == .appleID {
            let hasSavedSession = SigningBackendRegistry.shared.current.hasSavedSession(appleID: config.appleID)
            let hasPassword = !(SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? applePassword).isEmpty
            if (isLoggedInApple || hasSavedSession || hasPassword) && !config.appleID.isEmpty {
                progress = 0.25
                statusMessage = "正在为《\(app.appName)》签名注入最新 7 天官方描述文件..."
                do {
                    var signedAppURL: URL!
                    var signedIPAURL: URL!
                    let hasStoredToken = AppleAuthService.shared.getStoredSessionToken() != nil
                    let preferOfficialChannel = hasStoredToken || isLoggedInApple

                    if preferOfficialChannel {
                        do {
                            NSLog("[AutoSignManager] 正在通过 Apple 官方原生开发者协议通道 (AppleAuthService + ZSign) 签名《%@》...", app.appName)
                            (signedAppURL, signedIPAURL) = try await self.signIPAWithOfficialChannel(
                                ipaURL: ipaURL,
                                appName: app.appName,
                                originalBundleID: app.bundleID,
                                expectedTeamID: expectedTeamID
                            )
                        } catch {
                            let errStr = error.localizedDescription
                            let fallbackSuccess = false
                            if errStr.contains("7460") || errStr.contains("Maximum number of certificates") {
                                NSLog("[AutoSignManager] ⚠️ 检测到 7460 证书配额上限：已按安全策略停止自动吊销云端证书")
                                throw Self.certificateQuotaExceededError()
                            }
                            if !fallbackSuccess {
                                let isSessionOrRateLimit = errStr.contains("1100") || errStr.contains("session has expired") || errStr.contains("503") || errStr.contains("Temporarily Unavailable")
                                if !SigningBackendRegistry.shared.isUsingOfficialBackend && !isSessionOrRateLimit && !self.config.anisetteServerURL.isEmpty {
                                    NSLog("[AutoSignManager] ⚠️ 官方通道签名未完成，尝试备用 SideSigner 通道: %@", errStr)
                                    (signedAppURL, signedIPAURL) = try await SigningBackendRegistry.shared.current.signIPA(
                                        ipaURL: ipaURL,
                                        pairingFile: pairing,
                                        appName: app.appName,
                                        keepExtensions: app.isHostApp
                                    )
                                } else {
                                    throw error
                                }
                            }
                        }
                    } else if !config.anisetteServerURL.isEmpty {
                        do {
                            (signedAppURL, signedIPAURL) = try await SigningBackendRegistry.shared.current.signIPA(
                                ipaURL: ipaURL,
                                pairingFile: pairing,
                                appName: app.appName,
                                keepExtensions: app.isHostApp
                            )
                        } catch {
                            let errStr = error.localizedDescription
                            let fallbackSuccess = false
                            if errStr.contains("7460") || errStr.contains("Maximum number of certificates") {
                                NSLog("[AutoSignManager] ⚠️ 检测到 7460 证书配额上限：已按安全策略停止自动吊销云端证书")
                                throw Self.certificateQuotaExceededError()
                            }
                            if !fallbackSuccess {
                                NSLog("[AutoSignManager] ⚠️ SideSigner 续签失败，自动切换至 Apple 官方通道: %@", errStr)
                                (signedAppURL, signedIPAURL) = try await self.signIPAWithOfficialChannel(
                                    ipaURL: ipaURL,
                                    appName: app.appName,
                                    originalBundleID: app.bundleID,
                                    expectedTeamID: expectedTeamID
                                )
                            }
                        }
                    }
                    packageToInstall = signedIPAURL
                    if let plistData = try? Data(contentsOf: signedAppURL.appendingPathComponent("Info.plist")),
                       let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
                       let realID = plist["CFBundleIdentifier"] as? String, !realID.isEmpty {
                        finalBundleID = realID
                    }
                    didResignWithFreshProfile = true
                    if let idx = sideloadedApps.firstIndex(where: { $0.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame || $0.bundleID.caseInsensitiveCompare(finalBundleID) == .orderedSame }) {
                        sideloadedApps[idx].localIPAPath = signedIPAURL.path
                        sideloadedApps[idx].bundleID = finalBundleID
                        // expirationDate 不在此处写：安装尚未执行，提前落盘会让安装失败时也显示已续 7 天；改到安装成功分支统一写入
                        saveSideloadedApps()
                    }
                } catch {
                    let nsErr = error as NSError
                    if nsErr.domain == "GnoixSigning" && nsErr.code == 7460 {
                        // 证书配额上限：不在此处抢弹旧列表，交回外层入口统一进入单张证书撤销决策并自动重试
                        let msg = nsErr.localizedDescription
                        statusMessage = "云端开发证书已达上限 (7460)，等待选择要撤销的证书..."
                        return (false, msg)
                    }
                    NSLog("[AutoSignManager] 重新签名失败: %@，尝试使用已有安装包继续安装...", error.localizedDescription)
                }
            }
        }

        if app.isHostApp || app.bundleID == (Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix") {
            await HostUpdatePreparation.prepareForHostUpdate(stopVPN: true)
        }
        progress = 0.4
        statusMessage = "正在通过 iOS 17 RemotePairing RSD 隧道安装《\(app.appName)》..."

        var rsdProgress: Double = 0.0

        // 通过原生 IDevice 隧道安装
        var installSuccess = false
        var installErrorMessage = ""
        var didRunAutoThreeAppBypass = false

        for installAttempt in 0..<2 {
            installSuccess = false
            installErrorMessage = ""
            var attemptErrorTexts: [String] = []
            // 🌟 iOS 17.0 ~ 17.3：CoreDeviceProxy 尚不存在，优先恢复已验证可用的 Minimuxer 官方通道
            let osVer = ProcessInfo.processInfo.operatingSystemVersion
            let isPre174 = (osVer.majorVersion < 17) || (osVer.majorVersion == 17 && osVer.minorVersion < 4)
            if !installSuccess && isPre174 && pairing.hasLockdownCredentials && !CellularNetworkChecker.shared.isNoWiFi {
                do {
                    NSLog("[AutoSignManager] 正在通过 Minimuxer 本地通道写入桌面《%@》...", app.appName)
                    try await Task.detached(priority: .userInitiated) {
                        try await MinimuxerService.shared.installApp(
                            packageURL: packageToInstall,
                            bundleID: finalBundleID,
                            pairingFile: pairing
                        ) { [weak self] status, p in
                            Task { @MainActor [weak self] in
                                self?.statusMessage = status
                                self?.progress = 0.4 + p * 0.6
                            }
                        }
                    }.value
                    installSuccess = true
                } catch {
                    let miniErr = error.localizedDescription
                    installErrorMessage = miniErr
                    attemptErrorTexts.append(miniErr)
                    NSLog("[AutoSignManager] Minimuxer 写入桌面失败: %@", miniErr)
                }
            }

            if !installSuccess && (pairing.hasRemotePairingCredentials || pairing.hasLockdownCredentials) {
                do {
                    try await SideRemoteInstallerService.shared.installIPA(
                        packageURL: packageToInstall,
                        bundleID: finalBundleID,
                        pairingFile: pairing
                    ) { [weak self] status, p in
                        rsdProgress = max(rsdProgress, p)
                        Task { @MainActor [weak self] in
                            self?.statusMessage = status
                            self?.progress = 0.4 + p * 0.6
                        }
                    }
                    installSuccess = true
                } catch {
                    let rsdErr = (error as? SideRemoteInstallerService.FFIError)?.description ?? error.localizedDescription
                    installErrorMessage = rsdErr
                    attemptErrorTexts.append(rsdErr)
                    if rsdErr.lowercased().contains("invalidhostid"),
                       pairingFile?.hasRemotePairingCredentials != true {
                        markPairingCredentialRejected()
                    }
                    NSLog("[AutoSignManager] IDevice 写入桌面失败: %@", rsdErr)
                }
            }

            if installAttempt == 0, !installSuccess {
                let combinedErrorText = attemptErrorTexts.isEmpty
                    ? installErrorMessage
                    : attemptErrorTexts.joined(separator: "\n")
                let autoRes = await attemptAutoThreeAppBypassIfNeeded(
                    errorText: combinedErrorText,
                    appName: app.appName,
                    isFreeAppleIDRoute: signingRoute(for: app) == .appleID
                )
                if autoRes.succeeded {
                    didRunAutoThreeAppBypass = true
                    progress = 0.40
                    statusMessage = "正在重试安装《\(app.appName)》到桌面..."
                    continue
                }
                if autoRes.attempted, !autoRes.message.isEmpty {
                    installErrorMessage += "\n自动突破：\(autoRes.message)"
                }
            }
            break
        }

        if installSuccess {
            notePairingAccepted()
            progress = 1.0
            // 到期时间只在安装真正成功后落盘，避免出现“装失败却显示已续签”的假状态
            if didResignWithFreshProfile, let idx = sideloadedApps.firstIndex(where: { $0.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame || $0.bundleID.caseInsensitiveCompare(finalBundleID) == .orderedSame }) {
                sideloadedApps[idx].expirationDate = Date().addingTimeInterval(7 * 86400)
                // 顺带记录本次实际使用的签名 Team 与归属账号：续签时据此自动切号并判断能否直接续期描述文件
                if let effectiveTeamID = currentEffectiveTeamID, sideloadedApps[idx].teamID != effectiveTeamID {
                    sideloadedApps[idx].teamID = effectiveTeamID
                }
                if !config.appleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    sideloadedApps[idx].signedAppleID = config.appleID
                }
                saveSideloadedApps()
                recordSigningRoute(.appleID, forBundleID: sideloadedApps[idx].bundleID)
            }
            let cleanAppName = app.appName.replacingOccurrences(of: " ", with: "_")
            let backupURL = getPersistentIPADirectory().appendingPathComponent("\(cleanAppName).ipa")
            cleanupSignedOutputAfterInstall(
                signedIPAURL: packageToInstall,
                appBundleID: finalBundleID,
                isHostApp: app.isHostApp,
                backupIPAURL: app.isHostApp ? nil : backupURL
            )
            if app.isHostApp {
                refreshCertInfo()
                if let p12Data = UserDefaults.standard.data(forKey: "LCCertificateData") {
                    let pass = GnoixContainerManager.loadJITLessCertificatePassword().isEmpty
                        ? (UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "")
                        : GnoixContainerManager.loadJITLessCertificatePassword()
                    if !pass.isEmpty {
                        GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: pass)
                        GnoixContainerManager.shared.invalidateAllContainerSignatures()
                    }
                }
                let okMsg = "《\(app.appName)》已重签并覆盖安装，请从后台上滑退出后重新打开以生效。" + (didRunAutoThreeAppBypass ? "\n\n⚠️ 本次安装已自动执行 3 App 突破；建议重启 Gnoix 以退出进程级沙盒逃逸状态。" : "")
                statusMessage = okMsg
                return (true, okMsg)
            } else {
                let okMsg = "《\(app.appName)》已安装到桌面，请返回主屏幕查看。" + (didRunAutoThreeAppBypass ? "\n\n⚠️ 本次安装已自动执行 3 App 突破；建议重启 Gnoix 以退出进程级沙盒逃逸状态。" : "")
                statusMessage = okMsg
                return (true, okMsg)
            }
        } else {
            progress = 0.0
            let failMsg: String
            let friendlyErr = formatFreeAppLimitErrorIfNeeded(installErrorMessage)
            if installErrorMessage.lowercased().contains("invalidhostid") || friendlyErr != installErrorMessage {
                failMsg = friendlyErr
            } else {
                failMsg = "写入桌面失败：\(installErrorMessage)\n\n排查建议：\n1. 确认通道：Wi‑Fi/热点下 Lockdown 凭证可免 VPN 直连；仅 RemotePairing 凭证或纯蜂窝请开启 10.7.0.1 本地回环通道或内置回环；\n2. 双协议兜底：若当前仅有 iOS 27 端内配对的 RemotePairing 凭证，可再导入 GnoixPair 导出的 Lockdown 配对文件（同一设备会自动合并，提供免 VPN 直连）；\n3. 确认设备配对文件有效（系统大版本升级、抹除或解除信任后需重新生成）；\n4. 若桌面已有同 Bundle ID 的旧版应用，请先卸载后重试。"
            }
            statusMessage = failMsg
            if showAlertOnFailure {
                alertMessage = failMsg
                showingAlert = true
            }
            return (false, failMsg)
        }
    }

    /// 通过本地 OTA 方式将 App 写入桌面 (彻底免 Wi-Fi、免 VPN、免配对文件，蜂窝 4G/5G 均可秒装)
    @MainActor
    public func installExistingAppViaOTA(_ app: SideloadedApp) -> (success: Bool, message: String) {
        let fileManager = FileManager.default
        var ipaURL: URL?

        if let local = app.localIPAPath, fileManager.fileExists(atPath: local) {
            ipaURL = URL(fileURLWithPath: local)
        } else {
            let possible = SigningEngine.shared.getOutputIPADirectory().appendingPathComponent("\(app.appName.replacingOccurrences(of: " ", with: "_"))_signed.ipa")
            if fileManager.fileExists(atPath: possible.path) {
                ipaURL = possible
            }
        }

        guard let finalIPA = ipaURL else {
            let msg = "未找到《\(app.appName)》已签名的 IPA 安装包，请先重新签名。"
            self.statusMessage = msg
            return (false, msg)
        }

        let res = OTAInstallerService.shared.triggerLocalOTAInstall(
            ipaURL: finalIPA,
            bundleID: app.bundleID,
            appName: app.appName
        )
        return res
    }

    /// 将已管理的本地签名应用重新直接写入桌面
    public func installExistingAppToSpringboard(_ app: SideloadedApp) async -> (success: Bool, message: String) {
        guard !isProcessing else { return (false, "任务正在进行中...") }

        let route = signingRoute(for: app)
        // 1. 独立 P12 证书通道应用：原生安装路径为本地极速 OTA 免隧道直装
        if route == .customCertificate {
            logSigning(">>> [P12 证书] 检测到该应用由独立证书签名，启动本地极速 OTA 安装...")
            return await MainActor.run {
                return self.installExistingAppViaOTA(app)
            }
        }

        // 2. Apple ID 7 天签名通道应用：若配置了本地配对凭证，走局域网/RemotePairing 原生隧道连接系统 installation_proxy
        if let pairing = pairingFile, pairing.hasValidCredentials {
            let channel = LoopbackVPNManager.shared.assessInstallChannel(for: pairing)
            if !channel.ready {
                let tipMsg = channel.message
                await MainActor.run {
                    self.alertMessage = tipMsg
                    self.showingAlert = true
                }
                return (false, tipMsg)
            }
            let operationStart = Date()
            isProcessing = true
            let res = await performInstallAppToSpringboard(app: app, pairing: pairing)
            isProcessing = false
            // 7460 时统一转入证书撤销决策，撤销成功后自动重试本次写入桌面
            if !res.success, consumeCertReuseBlock(
                since: operationStart,
                context: .installExistingAppToSpringboard(app),
                fallbackMessage: res.message
            ) {
                let pausedMsg = "⏸ 已暂停写入桌面：云端开发证书名额已满 (7460)，请选择要撤销的证书后自动继续。"
                statusMessage = pausedMsg
                return (false, pausedMsg)
            }
            return res
        }

        // 3. Apple ID 免费个人开发签名 (7天 ID 签)：由于 iOS 系统机制限制，个人开发描述文件严禁走 OTA 安装，必须走设备配对通道！
        await MainActor.run {
            self.logSigning(">>> ⚠️ [通道直装] 当前设备尚未导入「设备配对文件」(.mobiledevicepairing)")
            self.logSigning(">>> 💡 为什么需要配对文件？")
            self.logSigning(">>> 苹果个人 Apple ID (7天签名) 的描述文件受 iOS 系统安全限制，无法通过 OTA 安装！")
            self.logSigning(">>> 必须通过 iOS 17 原生 RemotePairing 隧道直连系统底层 installation_proxy 写入桌面。")
            self.logSigning(">>> 📥 正在为您唤起配对文件导入器，请选择电脑/爱思助手导出的配对文件 (只需导入一次即可永久免电脑直装)...")
            self.showingPairingPicker = true
        }

        let tipMsg = "未导入设备配对文件（.mobiledevicepairing）。\n\nApple ID 7 天签名应用无法通过 OTA 安装，必须使用设备配对通道写入桌面。请前往「容器 → 设置 → 设备配对凭证」导入。"
        await MainActor.run {
            self.alertMessage = tipMsg
            self.showingAlert = true
        }
        return (false, tipMsg)
    }

    /// 从设备桌面彻底卸载 App，清理其描述文件并释放槽位配额
    public func uninstallAndRemoveApp(_ app: SideloadedApp) async -> (success: Bool, message: String) {
        guard !app.isHostApp else {
            return (false, "当前宿主应用无法从端内直接卸载")
        }

        await MainActor.run {
            self.isProcessing = true
            self.statusMessage = "正在从设备桌面卸载《\(app.appName)》..."
        }
        defer {
            Task { @MainActor in
                self.isProcessing = false
            }
        }

        var uninstallSuccess = false
        var detailMsg = ""

        let isLoopbackActive = LoopbackVPNManager.shared.is10_7_LoopbackActive

        // 核心防卡死：仅当配置了配对凭证且已开启回环 VPN 时才尝试底层静默卸载；未开 VPN 直接本地移除，绝不发起阻塞连接造成卡死假象
        if let pairing = pairingFile, pairing.hasValidCredentials, isLoopbackActive {
            do {
                // 最多等待 3.5 秒底层通讯，超时立即降级，绝不卡顿界面
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await SideRemoteInstallerService.shared.uninstallApp(bundleID: app.bundleID, pairing: pairing)
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: 3_500_000_000)
                        throw NSError(domain: "GnoixUninstall", code: -1, userInfo: [NSLocalizedDescriptionKey: "桌面卸载连接超时"])
                    }
                    try await group.next()
                    group.cancelAll()
                }
                uninstallSuccess = true
                detailMsg = "已从桌面卸载《\(app.appName)》并释放签名名额。"
            } catch {
                NSLog("[AutoSignManager] 卸载应用异常/超时: %@", error.localizedDescription)
                let errStr = error.localizedDescription.lowercased()

                if errStr.contains("not found") || errStr.contains("notfound") || errStr.contains("不存在") {
                    uninstallSuccess = true
                    detailMsg = "检测到《\(app.appName)》已在桌面删除，已清理本地记录并释放名额。"
                } else {
                    detailMsg = "已从列表移除《\(app.appName)》，但未能自动删除桌面图标，请回到桌面手动长按删除。"
                }
            }
        } else if !isLoopbackActive {
            // 未开 VPN 时 0 延迟秒级移除，绝不卡死
            detailMsg = "已从列表移除《\(app.appName)》。当前未开启回环 VPN，无法自动删除桌面图标，请回到桌面手动长按删除。"
        } else {
            detailMsg = "已从列表移除《\(app.appName)》。当前未导入设备配对文件，无法自动删除桌面图标，请回到桌面手动长按删除。"
        }

        await MainActor.run {
            self.sideloadedApps.removeAll(where: { $0.bundleID == app.bundleID })
            self.forgetSigningRoute(forBundleID: app.bundleID)
            self.cleanupIPAFiles(for: app)
            try? FileManager.default.removeItem(at: self.inactiveAppBackupDirectory(for: app.bundleID))
            self.saveSideloadedApps()
            self.cleanAndDeduplicateApps()
            self.statusMessage = detailMsg
        }

        return (uninstallSuccess, detailMsg)
    }

    /// 移除已安装应用记录 (兼容旧接口并触发真机卸载)
    public func removeSideloadedApp(_ app: SideloadedApp) {
        guard !app.isHostApp else {
            alertMessage = "当前宿主应用无法从端内直接卸载"
            showingAlert = true
            return
        }
        Task {
            let res = await uninstallAndRemoveApp(app)
            await MainActor.run {
                // 延迟 0.3 秒，确保上层 Sheet/Alert 完全 dismiss 后稳定展示操作结果弹窗，绝不造成卡死假象
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    self.alertMessage = res.message
                    self.showingAlert = true
                }
            }
        }
    }

    // MARK: - 轻量级 Active / Inactive 槽位切换（针对免费账号 3 槽位限制）

    /// 当前活跃的原生自签应用（计入免费账号 3 槽位）
    public var activeSideloadedApps: [SideloadedApp] {
        sideloadedApps.filter { !$0.isInactive }
    }

    /// 当前已休眠 (Inactive) 的原生自签应用（不占桌面名额，保留本地 IPA 随时一键恢复）
    public var inactiveSideloadedApps: [SideloadedApp] {
        sideloadedApps.filter { $0.isInactive }
    }

    /// 将系统 installd 返回的免费 3 应用上限错误翻译为清晰的中文引导。
    private func formatFreeAppLimitErrorIfNeeded(_ rawError: String) -> String {
        let lower = rawError.lowercased()
        let isLimitError = lower.contains("maximum number of apps for free development")
            || lower.contains("maximumnumberoffreedevelopment")
            || lower.contains("exceeded the maximum number of apps")
            || (lower.contains("free") && lower.contains("3") && (lower.contains("limit") || lower.contains("maximum")))
        guard isLimitError else { return rawError }
        let pluginHint = GnoixPluginCapabilityRegistry.shared.hasThreeAppBypassProvider
            ? "自动突破未成功，请前往「容器 → 设置 → 签名与证书 → 3 App 自动突破」检查插件状态/Profile 后重试。"
            : "请安装并启用「3 App 自动突破」插件，或在设置中开启自动突破后重试；也可长按已安装应用选择「休眠」或「卸载」腾出名额。"
        return "系统拒绝安装：免费 Apple ID 已达 3 个活跃应用上限。\(pluginHint)\n（原始信息：\(rawError)）"
    }

    /// 免费个人证书且未解除 3 应用限制时，激活新应用前提示是否先休眠 1 个现有活跃 Apple ID 应用（P12 应用不占槽位）
    public var needsSlotSwapForActivation: Bool {
        !isThreeAppLimitBypassed && activeAppleIDRoutedAppCount >= 3 && !isAutoThreeAppBypassAvailable
    }

    /// 可被换下休眠的活跃应用（排除本机宿主与不占名额的 P12 应用）
    public var swappableActiveApps: [SideloadedApp] {
        activeSideloadedApps.filter { !$0.isHostApp && signingRoute(for: $0) == .appleID }
    }

    /// 休眠应用沙盒数据本地备份目录（Documents/InactiveAppBackups/<bundleID>/）
    public func inactiveAppBackupDirectory(for bundleID: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let safeID = bundleID.replacingOccurrences(of: "/", with: "_")
        return docs.appendingPathComponent("InactiveAppBackups", isDirectory: true)
            .appendingPathComponent(safeID, isDirectory: true)
    }

    /// 将活跃的原生自签应用设为休眠 (Inactive)：
    /// 1) 优先通过 HouseArrest + AFC 完整备份该应用的 Documents / Library 沙盒数据；
    /// 2) 再从桌面卸载以释放 1 个免费签名名额，并在 Gnoix 列表中保留记录与本地 IPA，随时一键无损恢复。
    public func deactivateApp(_ app: SideloadedApp) async -> (success: Bool, message: String) {
        guard !app.isHostApp else {
            return (false, "当前宿主应用无法设为休眠")
        }
        guard getAvailableIPAURL(for: app) != nil else {
            return (false, "未找到《\(app.appName)》的本地缓存 IPA，休眠后将无法一键恢复；如需释放名额请直接卸载。")
        }

        await MainActor.run {
            self.isProcessing = true
            self.statusMessage = "正在备份《\(app.appName)》的应用数据..."
        }
        defer {
            Task { @MainActor in
                self.isProcessing = false
            }
        }

        let isLoopbackActive = LoopbackVPNManager.shared.is10_7_LoopbackActive
        var backedUpFiles = 0
        var backupWarning = ""
        var uninstalledFromSpringboard = false
        var note = ""

        if let pairing = pairingFile, pairing.hasValidCredentials, isLoopbackActive {
            // 1. 休眠前先备份应用沙盒数据（Documents + Library）
            let backupDir = inactiveAppBackupDirectory(for: app.bundleID)
            do {
                backedUpFiles = try await SideRemoteInstallerService.shared.backupAppContainerData(
                    bundleID: app.bundleID,
                    to: backupDir,
                    pairing: pairing
                )
            } catch {
                NSLog("[AutoSignManager] 休眠前备份《%@》数据失败: %@", app.appName, error.localizedDescription)
                backupWarning = "\n应用数据备份未完成（\(error.localizedDescription)），已继续休眠。"
            }

            // 2. 备份完毕后再卸载桌面图标以释放 1 个免费签名名额
            await MainActor.run {
                self.statusMessage = "数据备份完成（\(backedUpFiles) 个文件），正在释放桌面名额..."
            }
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await SideRemoteInstallerService.shared.uninstallApp(bundleID: app.bundleID, pairing: pairing)
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: 5_000_000_000)
                        throw NSError(domain: "GnoixDeactivate", code: -1, userInfo: [NSLocalizedDescriptionKey: "桌面卸载连接超时"])
                    }
                    try await group.next()
                    group.cancelAll()
                }
                uninstalledFromSpringboard = true
            } catch {
                let errStr = error.localizedDescription.lowercased()
                if errStr.contains("not found") || errStr.contains("notfound") || errStr.contains("不存在") {
                    uninstalledFromSpringboard = true
                } else {
                    note = "\n\n未能自动删除桌面图标（\(error.localizedDescription)），请回桌面手动删除以释放名额。"
                }
            }
        } else {
            note = "\n\n未开启回环 VPN 或未导入配对文件，无法自动备份数据与删除桌面图标，请开启后重试。"
        }

        await MainActor.run {
            if let idx = self.sideloadedApps.firstIndex(where: { $0.bundleID == app.bundleID }) {
                self.sideloadedApps[idx].isInactive = true
                self.sideloadedApps[idx].deactivatedDate = Date()
                self.sideloadedApps[idx].needsReinstall = true
                self.saveSideloadedApps()
            }
        }

        let backupSummary = backedUpFiles > 0 ? "已备份 \(backedUpFiles) 个数据文件" : "已保留本地安装包"
        let msg = uninstalledFromSpringboard
            ? "已将《\(app.appName)》设为休眠并释放 1 个名额（\(backupSummary)），随时可点击「恢复」装回。\(backupWarning)"
            : "已将《\(app.appName)》标记为休眠（\(backupSummary)）。\(backupWarning)\(note)"
        await MainActor.run {
            self.statusMessage = msg
        }
        return (true, msg)
    }

    /// 恢复激活 (Make Active) 已休眠的原生自签应用；如指定了 swapOutApp，会先自动备份并休眠它腾出名额，再装回目标应用并自动还原沙盒数据。
    public func activateApp(_ app: SideloadedApp, swapOutApp: SideloadedApp? = nil) async -> (success: Bool, message: String) {
        if let swapOut = swapOutApp {
            await MainActor.run {
                self.statusMessage = "正在先备份并休眠《\(swapOut.appName)》以腾出名额..."
            }
            let swapRes = await deactivateApp(swapOut)
            if !swapRes.success {
                return (false, "腾出名额失败：\(swapRes.message)")
            }
        }

        guard getAvailableIPAURL(for: app) != nil else {
            return (false, "未找到《\(app.appName)》的本地缓存安装包，请重新导入 IPA 安装。")
        }

        let installRes = await resignAndInstallApp(app)
        if installRes.success {
            // 装回桌面后，自动把休眠前备份的 Documents / Library 数据无损写回应用沙盒
            var restoredFiles = 0
            var restoreNote = ""
            let backupDir = inactiveAppBackupDirectory(for: app.bundleID)
            let updatedBundleID = await MainActor.run {
                self.sideloadedApps.first(where: { $0.bundleID == app.bundleID || $0.appName == app.appName })?.bundleID ?? app.bundleID
            }
            if FileManager.default.fileExists(atPath: backupDir.path),
               let pairing = pairingFile, pairing.hasValidCredentials,
               LoopbackVPNManager.shared.is10_7_LoopbackActive {
                await MainActor.run {
                    self.isProcessing = true
                    self.statusMessage = "正在还原《\(app.appName)》的应用数据..."
                }
                // 稍等 0.6s 让 installd 完成新容器初始化，再通过 HouseArrest 写回数据
                try? await Task.sleep(nanoseconds: 600_000_000)
                do {
                    restoredFiles = try await SideRemoteInstallerService.shared.restoreAppContainerData(
                        bundleID: updatedBundleID,
                        from: backupDir,
                        pairing: pairing
                    )
                    if restoredFiles > 0 {
                        restoreNote = "，并已还原 \(restoredFiles) 个应用数据文件"
                    }
                } catch {
                    NSLog("[AutoSignManager] 还原《%@》沙盒数据失败: %@", app.appName, error.localizedDescription)
                    restoreNote = "（应用数据还原未完成：\(error.localizedDescription)）"
                }
                await MainActor.run {
                    self.isProcessing = false
                }
            }

            await MainActor.run {
                if let idx = self.sideloadedApps.firstIndex(where: { $0.bundleID == app.bundleID || $0.appName == app.appName }) {
                    self.sideloadedApps[idx].isInactive = false
                    self.sideloadedApps[idx].deactivatedDate = nil
                    self.sideloadedApps[idx].needsReinstall = false
                    self.saveSideloadedApps()
                }
            }
            if let swapOut = swapOutApp {
                return (true, "已休眠《\(swapOut.appName)》并恢复《\(app.appName)》至桌面\(restoreNote)。")
            }
            return (true, "已恢复《\(app.appName)》至桌面\(restoreNote)。")
        }
        return installRes
    }

    // MARK: - 本地 / 外部 / URL IPA 导入与安装分发

    /// 触发本地 IPA 文件的安装方式选择弹窗（自签 vs 沙盒）
    public func requestInstallTargetSelection(forLocalIPA url: URL) {
        self.pendingInstallSigningRoute = nil
        self.pendingInstallDisplayName = nil
        self.pendingInstallAppleID = nil
        self.pendingInstallLocalIPA = url
        if let meta = try? IPAParserService.shared.inspectIPA(at: url) {
            self.pendingInstallLocalMetadata = meta
        } else {
            self.pendingInstallLocalMetadata = nil
        }
        self.showingInstallTargetPicker = true
    }

    /// 统一处理从外部共享 / 隔空投送 / 微信 / 文件 App「用 Gnoix 打开」的各类文件 (.ipa / .mobiledevicepairing / .p12 / .mobileprovision)
    public func handleExternalOpenFile(url: URL) {
        let ext = url.pathExtension.lowercased()
        NSLog("[AutoSignManager] 📥 收到外部文件打开请求: %@ (ext=%@)", url.lastPathComponent, ext)
        SystemLogManager.shared.log("收到外部打开文件: \(url.lastPathComponent)", level: .info, tag: "DocumentPicker")

        if ext == "ipa" {
            handleExternalOpenIPA(url: url)
            return
        }

        // Gnoix 宿主插件 (.gnoixplugin)：转存并弹窗确认安装
        if ext == "gnoixplugin" {
            presentPluginImportConfirmation(for: url)
            return
        }

        // VPN 扩展组件 (.gnoixvpnext)：走扩展管理器导入并内嵌
        if ext == "gnoixvpnext" {
            NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
            Task { @MainActor in
                let res = await ProxyVPNExtensionManager.shared.importPackage(from: url)
                self.alertMessage = res.message
                self.showingAlert = true
            }
            return
        }

        // 沙盒动态库插件 (.dylib / .deb)：导入到公共沙盒插件库 Documents/SharedTweaks
        if ext == "dylib" || ext == "deb" {
            NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
            Task { @MainActor in
                do {
                    let imported = try await GnoixContainerManager.shared.importSharedTweak(from: url)
                    let names = imported.joined(separator: "、")
                    self.alertMessage = imported.isEmpty
                        ? "已导入沙盒插件《\(url.lastPathComponent)》至公共插件库。"
                        : "已导入沙盒插件《\(names)》至公共插件库，前往「容器 → 应用详情 → 沙盒插件」即可启用。"
                } catch {
                    self.alertMessage = "导入沙盒插件失败：\(error.localizedDescription)"
                }
                self.showingAlert = true
            }
            return
        }

        // .zip 智能识别：包含 manifest.json 按宿主插件处理；包含 GnoixProxyTunnel.appex 按 VPN 扩展处理；否则存入 Inbox
        if ext == "zip" {
            Task.detached(priority: .userInitiated) {
                let detectedKind = Self.detectZipPayloadKind(at: url)
                await MainActor.run {
                    switch detectedKind {
                    case .gnoixPlugin:
                        self.presentPluginImportConfirmation(for: url)
                    case .vpnExtension:
                        NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
                        Task { @MainActor in
                            let res = await ProxyVPNExtensionManager.shared.importPackage(from: url)
                            self.alertMessage = res.message
                            self.showingAlert = true
                        }
                    case .generic:
                        self.saveIncomingFileToInbox(url)
                    }
                }
            }
            return
        }

        // 配对文件 (.mobiledevicepairing 或包含配对凭证的 .plist)
        if ext == "mobiledevicepairing" || ext == "plist" {
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = try DocumentPickerHelper.readFileDataSafely(from: url)
                    let pairing = try PairingFile.parse(from: data, fileName: url.lastPathComponent)
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
                        self.savePairingFile(pairing)
                        self.alertMessage = "已导入设备配对文件（UDID: \(pairing.udid)）。"
                        self.showingAlert = true
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.alertMessage = "解析外部传入的配对文件失败：\(error.localizedDescription)"
                        self.showingAlert = true
                    }
                }
            }
            return
        }

        // 证书或描述文件 (.p12 / .pfx / .mobileprovision) -> 自动存入 Gnoix Documents 沙盒目录并提示
        if ext == "p12" || ext == "pfx" || ext == "mobileprovision" {
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = try DocumentPickerHelper.readFileDataSafely(from: url)
                    if let docDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                        let destURL = docDir.appendingPathComponent(url.lastPathComponent)
                        try? FileManager.default.removeItem(at: destURL)
                        try data.write(to: destURL, options: .atomic)
                    }
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
                        self.alertMessage = "已保存《\(url.lastPathComponent)》至 Gnoix 目录，前往「容器 → 设置 → 导入独立 P12 证书」即可自动预填。"
                        self.showingAlert = true
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.alertMessage = "读取外部传入的证书文件失败：\(error.localizedDescription)"
                        self.showingAlert = true
                    }
                }
            }
            return
        }

        // 兜底：尝试识别是否为无标准后缀的配对文件；否则安全保存至 Documents/Inbox 并明确提示
        DispatchQueue.global(qos: .userInitiated).async {
            if let data = try? DocumentPickerHelper.readFileDataSafely(from: url),
               let pairing = try? PairingFile.parse(from: data, fileName: url.lastPathComponent),
               pairing.hasValidCredentials {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
                    self.savePairingFile(pairing)
                    self.alertMessage = "已自动识别并导入设备配对文件（UDID: \(pairing.udid)）。"
                    self.showingAlert = true
                }
                return
            }
            DispatchQueue.main.async {
                self.saveIncomingFileToInbox(url)
            }
        }
    }

    private enum IncomingZipKind {
        case gnoixPlugin
        case vpnExtension
        case generic
    }

    nonisolated private static func detectZipPayloadKind(at url: URL) -> IncomingZipKind {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let archive = try? Archive(url: url, accessMode: .read) else {
            return .generic
        }
        var hasManifest = false
        var hasVPNAppex = false
        for entry in archive {
            let p = entry.path.replacingOccurrences(of: "\\", with: "/").lowercased()
            let comps = p.split(separator: "/").map(String.init)
            if comps.count <= 2 && comps.last == "manifest.json" {
                hasManifest = true
            }
            if comps.contains("gnoixproxytunnel.appex") {
                hasVPNAppex = true
            }
            if hasManifest || hasVPNAppex { break }
        }
        if hasManifest { return .gnoixPlugin }
        if hasVPNAppex { return .vpnExtension }
        return .generic
    }

    private func saveIncomingFileToInbox(_ url: URL) {
        let fm = FileManager.default
        let fileName = url.lastPathComponent.isEmpty ? "shared-file" : url.lastPathComponent
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let staged = try DocumentPickerHelper.stageFileToSandboxSafely(from: url, subdirectory: "IncomingShare")
                defer { try? fm.removeItem(at: staged.deletingLastPathComponent()) }
                guard let docDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first else {
                    throw NSError(domain: "GnoixShare", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法访问 Documents 目录"])
                }
                let inboxDir = docDir.appendingPathComponent("Inbox", isDirectory: true)
                try fm.createDirectory(at: inboxDir, withIntermediateDirectories: true)
                let destURL = inboxDir.appendingPathComponent(fileName)
                try? fm.removeItem(at: destURL)
                try fm.copyItem(at: staged, to: destURL)
                DispatchQueue.main.async {
                    self.alertMessage = "已接收文件《\(fileName)》并保存至「Gnoix/Inbox」。"
                    self.showingAlert = true
                }
            } catch {
                DispatchQueue.main.async {
                    self.alertMessage = "接收文件《\(fileName)》失败：\(error.localizedDescription)"
                    self.showingAlert = true
                }
            }
        }
    }

    private func presentPluginImportConfirmation(for url: URL) {
        let fm = FileManager.default
        let stageSubdir = "IncomingPlugin-\(UUID().uuidString)"
        let stageDir = fm.temporaryDirectory.appendingPathComponent(stageSubdir, isDirectory: true)
        let stagedURL: URL
        do {
            stagedURL = try DocumentPickerHelper.stageFileToSandboxSafely(from: url, subdirectory: stageSubdir)
        } catch {
            try? fm.removeItem(at: stageDir)
            alertMessage = "无法读取插件文件：\(error.localizedDescription)"
            showingAlert = true
            return
        }

        let filename = url.lastPathComponent
        guard let presenter = Self.topMostViewControllerForAlert() else {
            try? fm.removeItem(at: stageDir)
            alertMessage = "当前界面无法弹出插件安装确认，请回到 Gnoix 前台后重试。"
            showingAlert = true
            return
        }

        let alert = UIAlertController(
            title: "安装 Gnoix 插件",
            message: "是否将 Gnoix 插件「\(filename)」导入到宿主？",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            try? fm.removeItem(at: stageDir)
        })
        alert.addAction(UIAlertAction(title: "安装", style: .default) { [weak self] _ in
            // 解压 + 拷贝 + ZSign 递归重签全量耗时操作放后台线程，避免大插件导入阻塞主线程
            Task { @MainActor [weak self] in
                defer { try? fm.removeItem(at: stageDir) }
                do {
                    let manifest = try await ModulePluginLoader.shared.installPluginAsync(from: stagedURL)
                    var msg: String
                    if ModulePluginLoader.shared.requiresBundleEmbedToLoadPlugins {
                        msg = "已暂存 Gnoix 插件「\(manifest.name)」(v\(manifest.version))。\n请前往「设置 → Gnoix 插件」点击「内嵌插件并重签安装」以完成加载。"
                    } else {
                        _ = ModulePluginLoader.shared.loadAll()
                        msg = "已安装 Gnoix 插件「\(manifest.name)」(v\(manifest.version))，如需完整刷新界面可重启 Gnoix。"
                    }
                    if let notice = ModulePluginLoader.shared.lastInstallResignNotice,
                       !notice.isEmpty,
                       !ModulePluginLoader.shared.requiresBundleEmbedToLoadPlugins {
                        msg += "\n\n" + notice
                    }
                    self?.alertMessage = msg
                    self?.showingAlert = true
                } catch {
                    self?.alertMessage = "插件导入失败：\(error.localizedDescription)"
                    self?.showingAlert = true
                }
            }
        })
        presenter.present(alert, animated: true)
    }

    private static func topMostViewControllerForAlert() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow }) ?? scenes.flatMap { $0.windows }.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    /// 处理外部打开的 IPA 文件 (从文件、隔空投送、微信等传入)
    public func handleExternalOpenIPA(url: URL) {
        NSLog("[AutoSignManager] 📥 接收到外部打开 IPA 请求: %@", url.path)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let stagedURL = try DocumentPickerHelper.stageFileToSandboxSafely(from: url, subdirectory: "IPAImports")
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
                    self.requestInstallTargetSelection(forLocalIPA: stagedURL)
                }
            } catch {
                NSLog("[AutoSignManager] ❌ 拷贝外部 IPA 失败: %@", error.localizedDescription)
                DispatchQueue.main.async {
                    self.alertMessage = "无法读取外部导入的 IPA 文件：\(error.localizedDescription)"
                    self.showingAlert = true
                }
            }
        }
    }

    /// 准备从直接 URL 进行安装，弹出目标选择
    public func prepareInstallFromURL(_ rawURL: String) {
        let urlString = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !urlString.isEmpty, let validURL = URL(string: urlString), validURL.scheme != nil else {
            self.alertMessage = "输入的下载链接无效，请检查后重试"
            self.showingAlert = true
            return
        }

        var appTitle = validURL.lastPathComponent.replacingOccurrences(of: ".ipa", with: "")
        if appTitle.isEmpty || appTitle.contains("?") {
            appTitle = "网络应用"
        }
        // 使用确定性 FNV-1a 64-bit 哈希，保证同一 URL 在冷启动/覆盖安装后始终映射到同一个任务 ID
        var hash: UInt64 = 14695981039346656037
        for byte in urlString.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let appId = Int(hash % 1_000_000) + 800_000_000
        let marketApp = IPAMarketApp(
            id: appId,
            title: appTitle,
            downloadUrl: urlString,
            sourceID: "direct_url",
            sourceName: "直接链接",
            customDownloadURL: urlString
        )
        self.pendingInstallURLApp = marketApp
        self.pendingInstallSigningRoute = nil
        self.pendingInstallAppleID = nil
        self.showingURLInstallTargetPicker = true
    }

    // MARK: - 快捷指令 / URL Scheme 统一入口

    public func handleURLScheme(url: URL) {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()

        // 0. 桌面 Widget 深链路由（状态组件 / 音乐组件）
        if scheme == "gnoix" && host == "widget" {
            handleWidgetURLScheme(path: path)
            return
        }

        // 0.05 分享扩展「用 Gnoix 打开」：兼容文件（IPA/插件/证书/任意文件）与 URL 共享请求
        if scheme == "gnoix" && host == "open-in-gnoix" {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let requestID = components?.queryItems?.first(where: { $0.name.lowercased() == "requestid" })?.value
            if let requestID, !requestID.isEmpty,
               requestID == lastHandledHostOpenRequestID,
               let handledAt = lastHandledHostOpenRequestTime,
               Date().timeIntervalSince(handledAt) < 15.0 {
                return
            }
            lastHandledHostOpenRequestID = requestID
            lastHandledHostOpenRequestTime = Date()
            switch GnoixShareBridge.consumeHostOpenRequest(requestID: requestID) {
            case .file(let fileURL):
                handleExternalOpenFile(url: fileURL)
            case .url(let sharedURL):
                let s = sharedURL.scheme?.lowercased() ?? ""
                if s == "gnoix" {
                    handleURLScheme(url: sharedURL)
                } else if (s == "http" || s == "https"), sharedURL.path.lowercased().hasSuffix(".ipa") {
                    NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
                    prepareInstallFromURL(sharedURL.absoluteString)
                } else {
                    self.alertMessage = "已收到分享链接：\n\(sharedURL.absoluteString)"
                    self.showingAlert = true
                }
            case .none:
                break
            }
            return
        }

        // 0.1 优先拦截外部打开或隔空投送的本地 IPA 文件
        if url.isFileURL || scheme == "file" || url.pathExtension.lowercased() == "ipa" {
            if url.pathExtension.lowercased() == "ipa" {
                handleExternalOpenIPA(url: url)
                return
            }
        }

        // 1. 优先检查是否为证书导入回调或证书导出请求 (支持 sidestore, gnoix, livecontainer, wftv)
        let supportedCertSchemes = ["sidestore", "gnoix", "livecontainer", "wftv", "cn.oily.gnoix"]
        if supportedCertSchemes.contains(scheme) && (host == "certificate" || path.contains("certificate")) {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let queryItems = components?.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]

            // 1.1 接收证书导入 (带有 cert 与 password 参数)
            // 第 0 批 hotd0g 防御：外部 URL 携带证书时禁止静默导入，必须经用户确认；无 UI 上下文直接拒绝并记录日志。
            if let certBase64 = queryItems["cert"], !certBase64.isEmpty {
                let password = queryItems["password"] ?? ""
                guard let p12Data = Data(base64Encoded: certBase64), p12Data.count >= 500 && p12Data.first == 0x30 else {
                    NSLog("[AutoSignManager] ⛔ gnoix://certificate 导入被拒绝：证书数据无效")
                    return
                }
                DispatchQueue.main.async {
                    guard let topVC = self.topViewControllerForPresenting() else {
                        NSLog("[AutoSignManager] ⛔ gnoix://certificate 导入被拒绝：无 UI 上下文可展示确认弹窗")
                        return
                    }
                    let alert = UIAlertController(
                        title: "确认导入免 JIT 证书？",
                        message: "检测到外部链接请求导入一张签名证书并替换当前容器证书槽。请确认来源可信后再继续。",
                        preferredStyle: .alert
                    )
                    alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                        NSLog("[AutoSignManager] 用户取消了 gnoix://certificate 证书导入")
                    })
                    alert.addAction(UIAlertAction(title: "确认导入", style: .default) { _ in
                        GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: password)
                        GnoixContainerManager.shared.invalidateAllContainerSignatures()
                        self.presentModernModalTopmost(.alert(title: "免 JIT 证书导入成功", message: "已导入免 JIT 签名证书，沙盒容器运行环境已就绪。", isSuccess: true))
                    })
                    topVC.present(alert, animated: true)
                }
                return
            }

            // 1.2 响应证书导出 (带有 callback 或 callback_template 参数)
            if queryItems["callback"] != nil || queryItems["callback_template"] != nil {
                handleCertificateExportScheme(url: url)
                return
            }
        }

        // 2. 其它快捷指令与续签路由
        guard let action = ShortcutsRouteHandler.shared.parse(url: url) else { return }

        switch action {
        case .renew(let force, let phase):
            Task {
                let res = await renewAllManagedAppsInBackground(phase: phase, isManual: false, manualForce: force)
                if !res.success && !config.sendNotificationOnComplete {
                    ShortcutsRouteHandler.shared.sendLocalNotification(
                        title: "Gnoix 自动续签提示",
                        body: res.message
                    )
                }
            }
        case .status:
            refreshCertInfo()
            ShortcutsRouteHandler.shared.sendLocalNotification(
                title: "Gnoix 证书状态",
                body: statusSummaryText
            )
        case .unknown(let path):
            print("未知的快捷指令路由: \(path)")
        }
    }

    // MARK: - 桌面 Widget 深链路由

    private func handleWidgetURLScheme(path: String) {
        let normalized = path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        if GnoixWidgetSnapshotPublisher.shared.handleWidgetMusicURL(path: normalized) {
            return
        }

        if normalized.contains("renew") {
            NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                if !self.isProcessing {
                    self.runManualRenew()
                }
            }
            return
        }

        if normalized.contains("plugins") || normalized.contains("settings") {
            NotificationCenter.default.post(name: NSNotification.Name("SwitchToSettingsTab"), object: nil)
            return
        }

        if normalized.contains("vpn") {
            NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                NotificationCenter.default.post(name: NSNotification.Name("GnoixOpenWidgetProxyVPN"), object: nil)
            }
            return
        }

        if normalized.contains("import") {
            NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                NotificationCenter.default.post(name: NSNotification.Name("GnoixOpenImportIPA"), object: nil)
            }
            return
        }

        if normalized.contains("sandbox") || normalized.contains("container") || normalized.contains("open") {
            NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
        }
    }

    // MARK: - LiveContainer 免 JIT 证书导入联动

    /// 供外部 LiveContainer 同步或手动导出 P12 使用的可选证书来源描述
    public struct ExternalCertOption: Identifiable, Equatable {
        public enum Source: Equatable {
            case appleAccount(email: String)
            case customCertificate
            case hostLocalSlot
        }

        public let id: String
        public let source: Source
        public let title: String
        public let teamID: String?
        public let teamName: String?
        public let certName: String?
        public let isLiveContainerOwner: Bool
        public let isHostTeam: Bool
        public let hasLocalCache: Bool
    }

    /// 识别已登记的外部 LiveContainer 所对应的归属账号与 Team ID（优先活跃实例）
    public func externalLiveContainerOwnerInfo() -> (emails: Set<String>, teamIDs: Set<String>, preferredEmail: String?) {
        let lcApps = sideloadedApps.filter { app in
            !app.isHostApp && (
                app.bundleID.lowercased().contains("livecontainer")
                    || app.appName.lowercased().contains("livecontainer")
            )
        }
        // 优先活跃应用，再兜底休眠应用
        let ordered = lcApps.filter { !$0.isInactive } + lcApps.filter { $0.isInactive }
        var emails = Set<String>()
        var teamIDs = Set<String>()
        var preferredEmail: String? = nil

        for app in ordered {
            let owner = resolveRenewalOwner(for: app)
            let resolvedEmail = owner.email?.trimmingCharacters(in: .whitespacesAndNewlines)
            let signedEmail = app.signedAppleID?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let email = (resolvedEmail?.isEmpty == false ? resolvedEmail : signedEmail), !email.isEmpty {
                emails.insert(email.lowercased())
                if preferredEmail == nil {
                    preferredEmail = email
                }
            }
            if let team = (owner.expectedTeamID ?? authoritativeTeamID(for: app))?.trimmingCharacters(in: .whitespacesAndNewlines),
               !team.isEmpty {
                teamIDs.insert(team.uppercased())
            }
        }
        return (emails, teamIDs, preferredEmail)
    }

    /// 汇总当前可用于同步到外部 LiveContainer / 导出的全部账号与证书选项（按 LC 归属 → 当前选中 → 已缓存 排序）
    public func availableExternalCertOptions() -> [ExternalCertOption] {
        let summaries = AppleAccountStore.shared.allSummaries()
        let lcOwners = externalLiveContainerOwnerInfo()
        let hostTeamID = GnoixContainerManager.getHostProvisioningProfileDetails().teamId?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()

        var hostSlotTeam: String? = nil
        var hostSlotName: String? = nil
        var hasHostSlotData = false
        if let mainP12 = UserDefaults.standard.data(forKey: "LCCertificateData"),
           mainP12.count >= 500 && mainP12.first == 0x30 {
            hasHostSlotData = true
            let kcPass = GnoixContainerManager.loadJITLessCertificatePassword()
            let pass = kcPass.isEmpty ? (UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "") : kcPass
            let info = GnoixContainerManager.getP12CertificateInfo(p12Data: mainP12, password: pass)
            hostSlotTeam = info.teamId?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            hostSlotName = info.certName
        }

        let activeDisplayEmail = displayedActiveAppleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fallbackActiveEmail = config.appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var options: [ExternalCertOption] = []
        var representedEmails = Set<String>()
        var representedTeams = Set<String>()

        func appendAppleOption(email: String, fallbackTeamID: String?, fallbackTeamName: String?) {
            let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerEmail = trimmedEmail.lowercased()
            guard !lowerEmail.isEmpty, representedEmails.insert(lowerEmail).inserted else { return }

            let cached = AppleAccountStore.shared.cachedP12(forEmail: trimmedEmail)
            let p12Info = cached.map { GnoixContainerManager.getP12CertificateInfo(p12Data: $0.p12Data, password: $0.password) }
            let rawTeam = (p12Info?.teamId ?? cached?.teamID ?? fallbackTeamID)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let teamID = (rawTeam?.isEmpty == false) ? rawTeam!.uppercased() : nil
            let teamMatchesHostSlot = (teamID != nil && hostSlotTeam != nil && teamID == hostSlotTeam)
                || (teamID == nil && summaries.count <= 1 && hasHostSlotData && fallbackTeamID == nil)
            let certName = p12Info?.certName ?? (teamMatchesHostSlot ? hostSlotName : nil)
            let hasLocalCache = (cached != nil) || teamMatchesHostSlot
            let isLCOwner = lcOwners.emails.contains(lowerEmail)
                || (teamID.map { lcOwners.teamIDs.contains($0) } ?? false)
            let isHostTeam = (teamID != nil && hostTeamID != nil && !hostTeamID!.isEmpty && teamID == hostTeamID)

            if let teamID {
                representedTeams.insert(teamID)
            }
            options.append(ExternalCertOption(
                id: "apple:\(lowerEmail)",
                source: .appleAccount(email: trimmedEmail),
                title: trimmedEmail,
                teamID: teamID,
                teamName: fallbackTeamName,
                certName: certName,
                isLiveContainerOwner: isLCOwner,
                isHostTeam: isHostTeam,
                hasLocalCache: hasLocalCache
            ))
        }

        for summary in summaries {
            appendAppleOption(email: summary.email, fallbackTeamID: summary.teamID, fallbackTeamName: summary.teamName)
        }
        if isLoggedInApple && !config.appleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let curTeam = rememberedTeamIDForCurrentAccount ?? certInfo.teamID
            let curTeamName = (curTeam != nil && curTeam == certInfo.teamID) ? certInfo.teamName : nil
            appendAppleOption(email: config.appleID, fallbackTeamID: curTeam, fallbackTeamName: curTeamName)
        }

        if let creds = SigningEngine.shared.getActiveCustomSigningCredentialsData(),
           creds.p12Data.count >= 500 && creds.p12Data.first == 0x30 {
            let info = GnoixContainerManager.getP12CertificateInfo(p12Data: creds.p12Data, password: creds.password)
            let customTeam = info.teamId?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if let customTeam, !customTeam.isEmpty {
                representedTeams.insert(customTeam)
            }
            options.append(ExternalCertOption(
                id: "custom:active",
                source: .customCertificate,
                title: "独立导入 P12 证书",
                teamID: customTeam,
                teamName: nil,
                certName: info.certName,
                isLiveContainerOwner: customTeam.map { lcOwners.teamIDs.contains($0) } ?? false,
                isHostTeam: (customTeam != nil && hostTeamID != nil && !hostTeamID!.isEmpty && customTeam == hostTeamID),
                hasLocalCache: true
            ))
        }

        if hasHostSlotData {
            let alreadyRepresented = (hostSlotTeam.map { representedTeams.contains($0) } ?? false)
            if !alreadyRepresented {
                options.append(ExternalCertOption(
                    id: "host:local_slot",
                    source: .hostLocalSlot,
                    title: "宿主本地免 JIT 证书",
                    teamID: hostSlotTeam,
                    teamName: nil,
                    certName: hostSlotName,
                    isLiveContainerOwner: hostSlotTeam.map { lcOwners.teamIDs.contains($0) } ?? false,
                    isHostTeam: true,
                    hasLocalCache: true
                ))
            }
        }

        // 稳定排序：外部 LC 归属账号 → 当前页面选中账号 → 已本地缓存 → 保持原顺序
        return options.enumerated().sorted { lhs, rhs in
            let l = lhs.element
            let r = rhs.element
            if l.isLiveContainerOwner != r.isLiveContainerOwner {
                return l.isLiveContainerOwner
            }
            let lIsActive: Bool = {
                guard case .appleAccount(let e) = l.source else { return false }
                let lower = e.lowercased()
                return lower == activeDisplayEmail || lower == fallbackActiveEmail
            }()
            let rIsActive: Bool = {
                guard case .appleAccount(let e) = r.source else { return false }
                let lower = e.lowercased()
                return lower == activeDisplayEmail || lower == fallbackActiveEmail
            }()
            if lIsActive != rIsActive {
                return lIsActive
            }
            if l.hasLocalCache != r.hasLocalCache {
                return l.hasLocalCache
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// 严格按目标账号 / 证书来源解析对应的 P12（多账号下绝不误回落宿主 LCCertificateData）
    public func resolveP12ForExternalSync(
        option: ExternalCertOption? = nil
    ) async throws -> (p12Data: Data, password: String, teamID: String?, certName: String?) {
        let effectiveOption = option ?? availableExternalCertOptions().first

        func finalize(_ data: Data, _ password: String) -> (p12Data: Data, password: String, teamID: String?, certName: String?) {
            let info = GnoixContainerManager.getP12CertificateInfo(p12Data: data, password: password)
            return (data, password, info.teamId?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), info.certName)
        }

        func readHostLocalSlot() -> (p12Data: Data, password: String, teamID: String?)? {
            guard let cached = UserDefaults.standard.data(forKey: "LCCertificateData"),
                  cached.count >= 500 && cached.first == 0x30 else {
                return nil
            }
            let kcPass = GnoixContainerManager.loadJITLessCertificatePassword()
            let pass = kcPass.isEmpty ? (UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "") : kcPass
            // 密码槽完全缺失时返回空密码只会产出无法导入的凭据，直接视为主槽不可用
            guard !pass.isEmpty else { return nil }
            let info = GnoixContainerManager.getP12CertificateInfo(p12Data: cached, password: pass)
            return (cached, pass, info.teamId?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
        }

        switch effectiveOption?.source {
        case .appleAccount(let email):
            // a) 优先命中该账号专属 Vault 缓存 P12（已过期则跳过，继续走宿主主槽/云端流程）
            if let cached = AppleAccountStore.shared.cachedP12(forEmail: email) {
                let expired = ZSignBridge.getCertExpirationDate(fromP12Data: cached.p12Data, password: cached.password)
                    .map { $0 < Date() } ?? false
                if !expired {
                    return finalize(cached.p12Data, cached.password)
                }
            }

            // b) 仅当宿主 LCCertificateData 的 Team ID 严格匹配目标账号（或单账号无 Team 历史态）时才允许复用
            let expectedTeamID = (effectiveOption?.teamID ?? AppleAccountStore.shared.record(forEmail: email)?.lastTeamID)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isSingleAccountLegacy = (expectedTeamID?.isEmpty ?? true) && AppleAccountStore.shared.allSummaries().count <= 1
            if let hostSlot = readHostLocalSlot() {
                let teamMatches: Bool = {
                    if let expected = expectedTeamID, !expected.isEmpty {
                        guard let slotTeam = hostSlot.teamID, !slotTeam.isEmpty else { return false }
                        return slotTeam.caseInsensitiveCompare(expected) == .orderedSame
                    }
                    return isSingleAccountLegacy
                }()
                if teamMatches {
                    return finalize(hostSlot.p12Data, hostSlot.password)
                }
            }

            // c) 在不改变当前 UI 选中账号的前提下，临时切号向 Apple 拉取该账号对应 Team 的开发证书
            // 切号失败必须中止：否则后续请求会沿用当前活跃账号的会话，跨账号申请证书烧配额或返回错误账号的证书
            guard let snapshot = beginScopedAppleAccount(email: email) else {
                throw NSError(
                    domain: "GnoixExport",
                    code: 409,
                    userInfo: [NSLocalizedDescriptionKey: "无法切换至账号 \(email) 的签名会话，已中止证书导出。\n\n请确认该账号已在本机登录且未被移除，重新登录后再试。"]
                )
            }
            defer { restoreScopedAccountSnapshot(snapshot) }
            // forceRefresh：调用方已在上方完成 Vault 缓存与宿主主槽的严格校验，此处必须跳过服务内部
            // 基于「当前账号记忆 Team」的免刷新快路径，防止其绕过 expectedTeamID 返回其他 Team 的证书
            let (p12Data, p12Password, _) = try await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(
                password: GnoixContainerManager.getOrCreateRandomJITLessPassword(),
                anisetteServerURL: self.config.anisetteServerURL,
                forceRefresh: true,
                expectedTeamID: (expectedTeamID?.isEmpty == false) ? expectedTeamID : nil
            )
            return finalize(p12Data, p12Password)

        case .customCertificate:
            guard let creds = SigningEngine.shared.getActiveCustomSigningCredentialsData(),
                  creds.p12Data.count >= 500 else {
                throw NSError(domain: "GnoixExport", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到已导入的独立 P12 证书，请先在「签名与证书」中重新导入。"])
            }
            return finalize(creds.p12Data, creds.password)

        case .hostLocalSlot, .none:
            if let hostSlot = readHostLocalSlot() {
                return finalize(hostSlot.p12Data, hostSlot.password)
            }
            if let (kcData, kcPass) = GnoixContainerManager.searchKeychainForSigningCertificate(),
               kcData.count >= 500 {
                return finalize(kcData, kcPass)
            }
            if let creds = SigningEngine.shared.getActiveCustomSigningCredentialsData(),
               creds.p12Data.count >= 500 {
                return finalize(creds.p12Data, creds.password)
            }
            let targetAppleID = config.appleID.isEmpty ? (SigningBackendRegistry.shared.current.getSavedAppleID() ?? "") : config.appleID
            if !targetAppleID.isEmpty {
                let res = try await SigningBackendRegistry.shared.current.exportCertificateConfig(appleID: targetAppleID)
                if let decoded = Data(base64Encoded: res.certBase64), decoded.count >= 500 {
                    return finalize(decoded, res.password)
                }
            }
            throw NSError(domain: "GnoixExport", code: 404, userInfo: [NSLocalizedDescriptionKey: "本地未检测到可用的免 JIT 证书。\n\n请前往「容器 → 设置」登录 Apple ID，或导入独立 P12 证书后再试。"])
        }
    }

    func handleCertificateExportScheme(url: URL) {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]

        let callbackTemplate = (queryItems["callback"] ?? queryItems["callback_template"])?.removingPercentEncoding ?? ""
        let explicitAppleID = queryItems["apple_id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetAppleID: String = {
            if let explicitAppleID, !explicitAppleID.isEmpty {
                return explicitAppleID
            }
            if let preferredLC = externalLiveContainerOwnerInfo().preferredEmail, !preferredLC.isEmpty {
                return preferredLC
            }
            return config.appleID.isEmpty ? (SigningBackendRegistry.shared.current.getSavedAppleID() ?? "") : config.appleID
        }()

        NSLog("[AutoSignManager] 收到 LiveContainer 证书导出请求，目标账号: %@，回调模板: %@", targetAppleID, callbackTemplate)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            self.presentModernModalTopmost(.exportCertificate(callbackTemplate: callbackTemplate, appleID: targetAppleID))
        }
    }

    /// 将高质感现代化居中模态卡片呈现在当前最顶层 ViewController 之上（带转场就绪重试，避免在 dismiss 动画中被系统静默忽略）
    @MainActor
    public func presentModernModalTopmost(_ modal: CustomModalType) {
        // 成功类提示统一改为顶部气泡通知，自动消失，无需手动确认
        if case .alert(let title, let message, true) = modal {
            GnoixToastCenter.shared.showSuccess(message, title: title)
            return
        }
        presentModernModalTopmost(modal, attempt: 0)
    }

    @MainActor
    private func presentModernModalTopmost(_ modal: CustomModalType, attempt: Int) {
        guard let windowScene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
                ?? UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
            NSLog("[AutoSignManager] ⚠️ presentModernModalTopmost 放弃：未找到前台窗口或根控制器")
            return
        }

        var topVC = rootVC
        while let presented = topVC.presentedViewController {
            topVC = presented
        }
        // 刚关闭设置页等场景下最顶层 VC 可能仍在 dismiss 转场中（此时 present 会被系统静默忽略）：
        // 沿 presenting 链回到已就绪的父级，若父级仍在展示被关闭的子 VC 或自身处于转场/未挂载窗口，则短延迟重试
        while topVC.isBeingDismissed, let parent = topVC.presentingViewController {
            topVC = parent
        }
        if topVC.isBeingDismissed || topVC.isBeingPresented || topVC.view.window == nil || topVC.presentedViewController != nil {
            guard attempt < 10 else {
                NSLog("[AutoSignManager] ⚠️ presentModernModalTopmost 放弃：顶层 VC 持续处于转场中 (attempt=%d)", attempt)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.presentModernModalTopmost(modal, attempt: attempt + 1)
            }
            return
        }

        struct TopModalWrapper: View {
            @State var modalState: CustomModalType?
            var onDismiss: () -> Void

            var body: some View {
                ModernModalHostView(
                    activeModal: $modalState,
                    onLogoutAppleID: {
                        AutoSignManager.shared.logoutAppleID()
                    }
                )
                .onChange(of: modalState) { newValue in
                    if newValue == nil {
                        onDismiss()
                    }
                }
            }
        }

        var hostingVC: UIHostingController<TopModalWrapper>!
        let wrapper = TopModalWrapper(modalState: modal) {
            hostingVC?.dismiss(animated: false, completion: nil)
        }
        hostingVC = UIHostingController(rootView: wrapper)
        hostingVC.modalPresentationStyle = .overFullScreen
        hostingVC.view.backgroundColor = .clear

        topVC.present(hostingVC, animated: false, completion: nil)
    }

    /// 查找当前最顶层可展示弹窗的 ViewController（无 UI 上下文返回 nil）
    public func topViewControllerForPresenting() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })
        var vc = window?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        while let current = vc, current.isBeingDismissed, let parent = current.presentingViewController {
            vc = parent
        }
        return vc
    }

    /// 一键直接向 LiveContainer 同步签名证书（多账号时弹窗明确选择账号与 Team，绝不覆写宿主免 JIT 主槽）
    @MainActor
    public func syncCertificateToLiveContainer(option: ExternalCertOption? = nil) {
        if option == nil {
            let options = availableExternalCertOptions()
            if options.count > 1 {
                let preselectedID: String = {
                    if let preferred = options.first {
                        return preferred.title
                    }
                    return config.appleID
                }()
                self.presentModernModalTopmost(.exportCertificate(callbackTemplate: "", appleID: preselectedID))
                return
            }
        }

        Task {
            do {
                let resolved = try await resolveP12ForExternalSync(option: option)
                let validP12Data = resolved.p12Data
                let password = resolved.password

                // 仅当证书属于当前宿主 Team 时才写入宿主沙盒免 JIT 主槽，避免多账号同步破坏宿主免 JIT
                syncJITLessCertIfHostTeam(p12Data: validP12Data, password: password, invalidateContainers: false)

                let certBase64 = validP12Data.base64EncodedString()
                var allowedChars = CharacterSet.urlQueryAllowed
                allowedChars.remove(charactersIn: ";/?:@&=+$, ")
                let encodedCert = certBase64.addingPercentEncoding(withAllowedCharacters: allowedChars) ?? certBase64
                let encodedPassword = password.addingPercentEncoding(withAllowedCharacters: allowedChars) ?? password

                // LiveContainer 官方原生 URL Scheme 导入协议
                let lcURLString = "livecontainer://certificate?cert=\(encodedCert)&password=\(encodedPassword)"
                guard let lcURL = URL(string: lcURLString) else {
                    self.presentModernModalTopmost(.alert(title: "生成同步链接失败", message: "LiveContainer 证书同步链接格式异常", isSuccess: false))
                    return
                }

                UIApplication.shared.open(lcURL, options: [:]) { success in
                    if !success {
                        // 如果无法直接唤起 LiveContainer，自动降级唤起系统分享面板供手动导入
                        self.exportCertificateAndShare(
                            option: option,
                            preResolved: (validP12Data, password, resolved.teamID)
                        )
                    }
                }
            } catch {
                self.presentModernModalTopmost(.alert(title: "同步免 JIT 证书失败", message: error.localizedDescription, isSuccess: false))
            }
        }
    }

    /// 手动导出 ALTCertificate.p12 并唤起系统分享面板 (供 LiveContainer 文件手动导入)
    @MainActor
    public func exportCertificateAndShare(
        option: ExternalCertOption? = nil,
        preResolved: (p12Data: Data, password: String, teamID: String?)? = nil
    ) {
        self.isProcessing = true
        self.statusMessage = "正在打包提取免 JIT 证书 (P12)...\n请稍候..."

        Task {
            defer {
                Task { @MainActor in
                    self.isProcessing = false
                }
            }
            do {
                let p12Data: Data
                let password: String
                let teamID: String?

                if let preResolved {
                    p12Data = preResolved.p12Data
                    password = preResolved.password
                    teamID = preResolved.teamID
                } else {
                    let resolved = try await resolveP12ForExternalSync(option: option)
                    p12Data = resolved.p12Data
                    password = resolved.password
                    teamID = resolved.teamID
                }

                let p12URL = FileManager.default.temporaryDirectory.appendingPathComponent("ALTCertificate.p12")
                try p12Data.write(to: p12URL, options: .atomic)

                // 1. 自动将密码复制到系统剪切板，彻底防止用户保存后找不到密码
                await MainActor.run {
                    UIPasteboard.general.string = password
                }

                // 2. 在临时目录下同时生成包含密码与团队 ID 的文本凭据文件
                // 密码写进文件名会随「存储到文件」/分享进 iCloud 备份，改为固定文件名（密码只写在凭据文本内）
                let passFileName = password.isEmpty ? "ALTCertificate_无密码.txt" : "ALTCertificate_密码.txt"
                let passURL = FileManager.default.temporaryDirectory.appendingPathComponent(passFileName)
                let passContent = """
                ==========================================
                Gnoix 沙盒容器免 JIT 证书凭据
                ==========================================
                证书文件: ALTCertificate.p12
                团队 ID: \(teamID ?? "未知")
                证书密码: \(password)
                导出时间: \(Date())

                💡 使用说明:
                在官方 LiveContainer 或其他沙盒工具中，选择导入 ALTCertificate.p12，并输入上述证书密码即可激活免 JIT 运行环境。
                ==========================================
                """
                try? passContent.data(using: .utf8)?.write(to: passURL)

                // 唤起系统原生分享面板 (仅传入文件 URL，确保系统「存储到“文件”」和隔空投送百分百正常识别)
                guard let windowScene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
                      let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
                    return
                }
                var topVC = rootVC
                while let presented = topVC.presentedViewController {
                    topVC = presented
                }

                let shareItems: [Any] = [p12URL, passURL]
                let activityVC = UIActivityViewController(activityItems: shareItems, applicationActivities: nil)
                if let popover = activityVC.popoverPresentationController {
                    popover.sourceView = topVC.view
                    popover.sourceRect = CGRect(x: topVC.view.bounds.midX, y: topVC.view.bounds.midY, width: 0, height: 0)
                    popover.permittedArrowDirections = []
                }
                topVC.present(activityVC, animated: true, completion: nil)
            } catch {
                // 修复双重弹窗 Bug：仅呈现单个顶层定制卡片，不触发系统白色弹窗
                self.presentModernModalTopmost(.alert(title: "证书导出失败", message: error.localizedDescription, isSuccess: false))
            }
        }
    }

    /// 唤起系统分享面板，供用户一键导入全能签、轻松签或存储至“文件”
    @MainActor
    public func shareFile(_ fileURL: URL) {
        guard let windowScene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
            return
        }
        var topVC = rootVC
        while let presented = topVC.presentedViewController {
            topVC = presented
        }
        let activityVC = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = topVC.view
            popover.sourceRect = CGRect(x: topVC.view.bounds.midX, y: topVC.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        topVC.present(activityVC, animated: true, completion: nil)
    }

    // MARK: - 桌面安装前自检机制 (Pre-Flight Check)

    public struct InstallPreflightCheckResult {
        public let canProceed: Bool
        public let warningMessage: String?
        public let errorMessage: String?
    }

    public func performInstallPreflightCheck(bundleID: String, pairing: PairingFile?) -> InstallPreflightCheckResult {
        // 1. 配对文件有效性校验
        guard let pairing = pairing else {
            return InstallPreflightCheckResult(
                canProceed: false,
                warningMessage: nil,
                errorMessage: "未导入设备配对文件，请前往「容器 → 设置 → 设备配对凭证」导入。"
            )
        }
        guard pairing.hasValidCredentials else {
            return InstallPreflightCheckResult(
                canProceed: false,
                warningMessage: nil,
                errorMessage: "当前配对文件缺少有效凭证，请前往「容器 → 设置 → 设备配对凭证」重新导入。"
            )
        }

        // 2. Bundle ID 格式与规范校验
        let trimmedID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedID.isEmpty {
            return InstallPreflightCheckResult(
                canProceed: false,
                warningMessage: nil,
                errorMessage: "应用 Bundle ID 不能为空。"
            )
        }
        if trimmedID.lowercased().hasPrefix("com.apple.") {
            return InstallPreflightCheckResult(
                canProceed: false,
                warningMessage: nil,
                errorMessage: "Bundle ID 严禁使用 'com.apple.' 系统保留前缀，iOS 将直接拒绝安装。请在签名设置中修改 Bundle ID。"
            )
        }
        let validBundlePattern = "^[A-Za-z0-9.-]+$"
        if trimmedID.range(of: validBundlePattern, options: .regularExpression) == nil {
            return InstallPreflightCheckResult(
                canProceed: false,
                warningMessage: nil,
                errorMessage: "Bundle ID '\(trimmedID)' 包含非法字符（仅支持英文字母、数字、点号和连字符）。"
            )
        }

        // 3. 网络与 VPN / 代理干扰检测
        var warning: String? = nil
        let utunInfo = LoopbackVPNManager.shared.getActiveUtunInfo()
        if utunInfo.active {
            let ip = utunInfo.ipAddress ?? ""
            if !ip.hasPrefix("10.7.") {
                // 检测到非 10.7 专用回环的第三方代理 VPN (如小火箭、Clash、Surge、Loon 等)
                warning = "检测到 VPN 隧道正在运行（\(utunInfo.interfaceName ?? "utun") / \(ip)），如安装失败请确认当前通道支持 10.7.0.1 回环，或切换至本地回环通道。"
            }
        } else if CellularNetworkChecker.shared.isNoWiFi && !LoopbackVPNManager.shared.is10_7_LoopbackActive {
            warning = "当前处于蜂窝网络且未开启 10.7.0.1 本地回环通道，若隧道连接失败，请开启回环通道或连接 Wi-Fi / 热点后重试。"
        }

        return InstallPreflightCheckResult(
            canProceed: true,
            warningMessage: warning,
            errorMessage: nil
        )
    }
}

private struct GnoixExtensionSelectionSheet: View {
    let appName: String
    let extensions: [String]
    var disabledExtensions: [(name: String, badge: String, reason: String)] = []
    let onConfirm: (Set<String>) -> Void
    let onCancel: () -> Void

    @State private var selected: Set<String>

    init(
        appName: String,
        extensions: [String],
        disabledExtensions: [(name: String, badge: String, reason: String)] = [],
        onConfirm: @escaping (Set<String>) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.appName = appName
        self.extensions = extensions
        self.disabledExtensions = disabledExtensions
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        _selected = State(initialValue: Set(extensions))
    }

    private static func isCoreExtension(_ name: String) -> Bool {
        let base = name.lowercased().replacingOccurrences(of: ".appex", with: "")
        return base == "liveprocess" || base == "gnoixprocess"
    }

    private static func isVPNExtension(_ name: String) -> Bool {
        let base = name.lowercased().replacingOccurrences(of: ".appex", with: "")
        return base == "gnoixloopbacktunnel" || base == "gnoixproxytunnel" || base.contains("vpn") || base.contains("tunnel") || base.contains("loopback")
    }

    private static func badgeText(for name: String) -> String? {
        let base = name.lowercased().replacingOccurrences(of: ".appex", with: "")
        if base == "liveprocess" || base == "gnoixprocess" { return "多任务核心" }
        if base == "gnoixproxytunnel" { return "内置代理 VPN 扩展" }
        if base == "gnoixloopbacktunnel" { return "内置回环 VPN 扩展" }
        if base.contains("vpn") || base.contains("tunnel") || base.contains("loopback") { return "VPN 扩展" }
        if base.contains("share") { return "系统分享" }
        if base.contains("widget") { return "桌面小组件" }
        if base.contains("notification") { return "通知扩展" }
        return nil
    }

    private static func badgeColor(for name: String) -> Color {
        if isCoreExtension(name) { return .blue }
        if isVPNExtension(name) { return .green }
        return .secondary
    }

    private var primaryButtonTitle: String {
        if selected.isEmpty { return "移除全部扩展并继续" }
        if selected.count == extensions.count { return "保留全部扩展并继续 (\(extensions.count) 个)" }
        return "保留所选 \(selected.count) 个扩展并继续"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List {
                    if !extensions.isEmpty {
                        Section {
                            ForEach(extensions, id: \.self) { ext in
                                Button {
                                    if selected.contains(ext) {
                                        selected.remove(ext)
                                    } else {
                                        selected.insert(ext)
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: selected.contains(ext) ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 20))
                                            .foregroundColor(selected.contains(ext) ? .blue : .secondary)
                                        Text(ext)
                                            .font(.system(size: 15, weight: .medium))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        if let badge = Self.badgeText(for: ext) {
                                            let color = Self.badgeColor(for: ext)
                                            Text(badge)
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundColor(color)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 3)
                                                .background(Capsule().fill(color.opacity(0.12)))
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .padding(.vertical, 2)
                            }
                        } header: {
                            Text("选择要保留的扩展 (\(extensions.count) 个)")
                        } footer: {
                            Text("保留的扩展将复用主应用描述文件与 App ID 名额；未勾选的扩展会被移除。")
                        }
                    }

                    if !disabledExtensions.isEmpty {
                        Section {
                            ForEach(disabledExtensions, id: \.name) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 12) {
                                        Image(systemName: "slash.circle")
                                            .font(.system(size: 20))
                                            .foregroundColor(.secondary.opacity(0.45))
                                        Text(item.name)
                                            .font(.system(size: 15, weight: .medium))
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(item.badge)
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundColor(.orange)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(Color.orange.opacity(0.12)))
                                    }
                                    Text(item.reason)
                                        .font(.system(size: 11.5))
                                        .foregroundColor(.secondary)
                                        .padding(.leading, 32)
                                }
                                .padding(.vertical, 2)
                            }
                        } header: {
                            Text("无法保留 · 将自动跳过 (\(disabledExtensions.count) 个)")
                        }
                    }
                }
                .listStyle(.insetGrouped)

                VStack(spacing: 10) {
                    Button {
                        onConfirm(selected)
                    } label: {
                        Text(primaryButtonTitle)
                            .font(.system(size: 16, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
            .navigationTitle("《\(appName)》选择扩展")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消安装") {
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(selected.count == extensions.count ? "全不选" : "全选") {
                        selected = selected.count == extensions.count ? Set<String>() : Set(extensions)
                    }
                }
            }
        }
    }
}
