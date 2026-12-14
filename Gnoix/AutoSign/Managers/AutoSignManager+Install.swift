import Foundation
import GnoixPluginKit
import SwiftUI
import ZIPFoundation

@MainActor
extension AutoSignManager {
    // MARK: - 安装与重签外部第三方 IPA
    
    /// 弹窗让用户勾选需要保留的扩展组件（PlugIns/*.appex）一起签名
    /// 返回值: 选中的扩展文件名集合（空集合 = 移除全部扩展）, nil = 用户取消安装
    private func promptKeepExtensionsChoice(appName: String, extensions: [String], isFreeAppleID: Bool) async -> Set<String>? {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                guard let scene = UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene })
                    .first(where: { $0.activationState == .foregroundActive }) ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                      let rootVC = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene.windows.first?.rootViewController else {
                    continuation.resume(returning: Set<String>())
                    return
                }
                var topVC = rootVC
                while let presented = topVC.presentedViewController {
                    topVC = presented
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
                    isFreeAppleID: isFreeAppleID,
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
        keepExtensionsOverride: Bool? = nil
    ) async -> (success: Bool, signedURL: URL?, message: String) {
        guard !isProcessing else {
            return (false, nil, "当前有任务正在执行，请稍候...")
        }
        
        // 恰时 Team 选择：免费 Apple ID 模式下，多 Team 且无记忆/无历史时先引导用户选定签名 Team，取消则不执行。
        // 本函数仅由前台交互（手动安装/重签/恢复/商店安装）调用；后台续签不走此函数，不会触发弹窗等待。
        if isLoggedInApple && !hasCustomCertificate {
            guard await ensureTeamSelectionForInteractiveUse() else {
                return (false, nil, "已取消签名 Team 选择，未执行安装")
            }
        }
        
        let effectiveBundleIDOverride: String? = {
            if let explicit = targetBundleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            if let pending = self.pendingTargetBundleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !pending.isEmpty {
                return pending
            }
            return nil
        }()
        self.pendingTargetBundleIDOverride = nil
        
        let operationStart = Date()
        isProcessing = true
        signingCompletedSuccessfully = false
        lastSignedPackageURL = nil
        lastSignedApp = nil
        currentSigningAppName = url.lastPathComponent
        signingLogs = [">>> [Gnoix Signer] 正在初始化签名引擎..."]
        progress = 0.08
        
        // 核心前置门禁：免费 Apple ID 模式必须已具备设备配对文件与回环 VPN，绝不在无连接状态下盲目进入签名造成卡死假象
        if !hasCustomCertificate {
            if pairingFile == nil || !pairingFile!.hasValidCredentials {
                isProcessing = false
                progress = 0.0
                let msg = "⚠️ 未导入设备配对文件！\n\n免费 Apple ID 签名安装需要与本地 iOS 核心通信。请先在【自动签名】中导入您的设备配对文件 (.mobiledevicepairing 或 .plist) 后再进行安装。"
                statusMessage = msg
                logSigning(">>> ❌ \(msg)")
                return (false, nil, msg)
            }
            if !LoopbackVPNManager.shared.is10_7_LoopbackActive {
                isProcessing = false
                progress = 0.0
                let msg = "⚠️ 本地回环通道未就绪！\n\n免费 Apple ID 签名安装需要 10.7.0.1 回环通道。两种方式任选其一：\n• 已配置软路由/路由器回流的用户：确认 10.7.0.1 反射规则生效即可，无需 VPN；\n• 其他用户：前往「系统设置 - VPN」开启 LocalDevVPN / WireGuard。\n\n可在「通道体检」中一键确认当前命中的通道。"
                statusMessage = msg
                logSigning(">>> ❌ \(msg)")
                return (false, nil, msg)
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
        
        do {
            // A. 毫秒级提取元数据
            let metadata = try IPAParserService.shared.inspectIPA(at: url)
            currentSigningAppName = metadata.appName
            let hostBundleID = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
            let cleanHostID = IPAParserService.stripAllTeamIDSuffixes(from: hostBundleID).lowercased()
            let cleanTargetID = IPAParserService.stripAllTeamIDSuffixes(from: metadata.bundleID).lowercased()
            let isCloneWithOverride = (effectiveBundleIDOverride?.isEmpty == false)
            let isTargetHostApp = !isCloneWithOverride && IPAParserService.isHostApplication(bundleID: metadata.bundleID, appName: metadata.appName)
            logSigning(">>> 读取成功: 《\(metadata.appName)》 (BundleID: \(metadata.bundleID), 版本: \(metadata.version), 宿主覆盖: \(isTargetHostApp ? "是" : "否")\(isCloneWithOverride ? ", 指定/复用 Bundle ID: \(effectiveBundleIDOverride!)" : ""))")

            // A.1 识别 IPA 是否包含 PlugIns / Extensions 扩展组件：
            // 若仅包含 LiveProcess / GnoixProcess 多任务核心扩展，默认自动保留签名不再弹窗打扰；
            // 若包含其他普通扩展（如小组件、通知/分享扩展等），弹窗交由用户选择是否保留。
            let detectedExtensions = IPAParserService.shared.inspectExtensionsInIPA(at: url)
            let nonMultitaskExtensions = detectedExtensions.filter { ext in
                let base = ext.lowercased().replacingOccurrences(of: ".appex", with: "")
                return base != "liveprocess" && base != "gnoixprocess"
            }
            let resolvedKeepExtensions: Bool
            let resolvedAllowedExtensionNames: Set<String>?
            if let explicit = keepExtensionsOverride {
                resolvedKeepExtensions = explicit
                resolvedAllowedExtensionNames = explicit ? Set(detectedExtensions) : Set<String>()
            } else if !detectedExtensions.isEmpty && nonMultitaskExtensions.isEmpty {
                resolvedKeepExtensions = true
                resolvedAllowedExtensionNames = Set(detectedExtensions)
                logSigning(">>> 🧩 检测到多任务核心扩展 (\(detectedExtensions.joined(separator: ", ")))，已默认保留并签名")
            } else if !detectedExtensions.isEmpty {
                logSigning(">>> 🔍 检测到 IPA 包含 \(detectedExtensions.count) 个扩展: \(detectedExtensions.joined(separator: ", "))")
                statusMessage = "检测到 \(detectedExtensions.count) 个扩展组件，等待选择..."
                guard let selectedSet = await promptKeepExtensionsChoice(
                    appName: metadata.appName,
                    extensions: detectedExtensions,
                    isFreeAppleID: !hasCustomCertificate
                ) else {
                    isProcessing = false
                    progress = 0.0
                    statusMessage = "已取消安装"
                    logSigning(">>> ℹ️ 用户取消了《\(metadata.appName)》的安装")
                    return (false, nil, "已取消安装")
                }
                resolvedAllowedExtensionNames = selectedSet
                resolvedKeepExtensions = !selectedSet.isEmpty
                if selectedSet.isEmpty {
                    logSigning(">>> 🧹 用户选择：移除全部扩展仅签主应用")
                } else {
                    let sortedNames = detectedExtensions.filter { selectedSet.contains($0) }.joined(separator: ", ")
                    logSigning(">>> ✅ 用户选择：保留 \(selectedSet.count)/\(detectedExtensions.count) 个扩展并签名 (\(sortedNames))")
                }
            } else {
                resolvedKeepExtensions = false
                resolvedAllowedExtensionNames = nil
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
            
            // 检查 3 个 App ID 槽位限制（仅限免费 Apple ID，导入独立/长期证书或显式复用已占用 App ID 则不误拦截）
            let existingIdx = sideloadedApps.firstIndex(where: {
                if let overrideID = effectiveBundleIDOverride, !overrideID.isEmpty {
                    let normOverride = IPAParserService.normalizeBundleIdentifier(overrideID, specificTeamID: currentEffectiveTeamID)
                    let normItem = IPAParserService.normalizeBundleIdentifier($0.bundleID, specificTeamID: currentEffectiveTeamID)
                    return $0.bundleID.caseInsensitiveCompare(overrideID) == .orderedSame || (!normOverride.isEmpty && normOverride == normItem)
                }
                return $0.bundleID == metadata.bundleID || $0.appName == metadata.appName
            })
            let activeNonBootstrapCount = isCloneWithOverride
                ? sideloadedApps.filter { !$0.isHostApp }.count
                : sideloadedApps.count
            // 宿主若为非规范 Bundle ID，重签/更新后将作为独立新应用安装至主屏幕，占用新槽位
            let isHostNonStandardNewInstall = isTargetHostApp && GnoixHostIdentity.isNonStandardIDForNewInstall
            let willConsumeNewSlot = (!isTargetHostApp && existingIdx == nil && !isCloneWithOverride) || isHostNonStandardNewInstall
            if !hasCustomCertificate && willConsumeNewSlot && activeNonBootstrapCount >= 3 {
                isProcessing = false
                progress = 0.0
                let limitMsg: String = {
                    if isHostNonStandardNewInstall {
                        return "⚠️ 检测到当前运行的 Gnoix 为非规范 Bundle ID (\(hostBundleID))，本次安装将采用规范 ID (\(GnoixHostIdentity.canonicalBundleID ?? "cn.oily.gnoix.<TeamID>")) 作为全新应用写入桌面。\n\n由于免费 Apple ID 最多同时激活 3 个桌面自签应用（当前已达 \(activeNonBootstrapCount)/3 上限），必须先在手机桌面上卸载一个自签应用（可先长按卸载旧版 Gnoix 或其它未使用的应用），腾出名额后才能成功安装，否则 iOS 将拒绝安装！"
                    }
                    return "免费 Apple ID 最多同时激活 3 个 App ID（当前已达 \(activeNonBootstrapCount)/3 槽位上限）。请先在下方应用列表「...」菜单中点击「从列表中移除 (释放配额)」，或在安装弹窗选择复用已占用的 App ID 后再导入新应用。"
                }()
                statusMessage = limitMsg
                logSigning(">>> ❌ \(limitMsg)")
                return (false, nil, limitMsg)
            }
            
            var packageToInstall = url
            var finalBundleID = effectiveBundleIDOverride ?? (isTargetHostApp ? hostBundleID : metadata.bundleID)
            
            // 永久备份原始 IPA 文件到 Application Support/AutoSignIPAs，保证后续一键续签永久可用
            let persistentDir = getPersistentIPADirectory()
            let cleanName = metadata.appName.replacingOccurrences(of: " ", with: "_")
            let backupIPAURL = persistentDir.appendingPathComponent("\(cleanName).ipa")
            if url.standardizedFileURL != backupIPAURL.standardizedFileURL {
                try? FileManager.default.removeItem(at: backupIPAURL)
                try? FileManager.default.copyItem(at: url, to: backupIPAURL)
            }
            var persistentIPAPath: String = backupIPAURL.path
            logSigning(">>> 正在同步持久化归档至本地沙盒...")
            try? await Task.sleep(nanoseconds: 60_000_000)
            
            // B. 签名与描述文件注入 (若导入了独立 P12 证书，绝对优先使用独立证书签名)
            let shouldUseAppleID = !hasCustomCertificate && (!config.appleID.isEmpty || isLoggedInApple)
            
            if shouldUseAppleID {
                if config.appleID.isEmpty, let savedID = SigningBackendRegistry.shared.current.getSavedAppleID(), !savedID.isEmpty {
                    config.appleID = savedID
                    saveConfig()
                }
                let hasSavedSession = SigningBackendRegistry.shared.current.hasSavedSession(appleID: config.appleID)
                let hasPassword = !(SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? applePassword).isEmpty
                
                guard (isLoggedInApple || hasSavedSession || hasPassword) && !config.appleID.isEmpty else {
                    let noIDMsg = "请先在「设置」中登录 Apple ID 获取官方签名配额"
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
                statusMessage = "正在通过 Apple ID (7天) 为《\(metadata.appName)》签名..."
                var signedAppURL: URL!
                var signedIPAURL: URL!
                
                let hasStoredToken = AppleAuthService.shared.getStoredSessionToken() != nil
                let preferOfficialChannel = isCloneWithOverride || hasStoredToken || isLoggedInApple
                
                if preferOfficialChannel {
                    do {
                        self.logSigning(">>> 正在通过 Apple 官方原生开发者协议通道 (AppleAuthService + ZSign) 签名...")
                        (signedAppURL, signedIPAURL) = try await self.signIPAWithOfficialChannel(
                            ipaURL: url,
                            appName: metadata.appName,
                            originalBundleID: effectiveBundleIDOverride ?? (isTargetHostApp ? hostBundleID : metadata.bundleID),
                            targetBundleIDOverride: effectiveBundleIDOverride,
                            keepExtensions: resolvedKeepExtensions,
                            allowedExtensionNames: resolvedAllowedExtensionNames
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
                                password: "password",
                                anisetteServerURL: self.config.anisetteServerURL,
                                forceRefresh: true
                            )
                            if let res = try? await self.signIPAWithOfficialChannel(
                                ipaURL: url,
                                appName: metadata.appName,
                                originalBundleID: effectiveBundleIDOverride ?? (isTargetHostApp ? hostBundleID : metadata.bundleID),
                                targetBundleIDOverride: effectiveBundleIDOverride,
                                keepExtensions: resolvedKeepExtensions,
                                allowedExtensionNames: resolvedAllowedExtensionNames
                            ) {
                                (signedAppURL, signedIPAURL) = res
                                fallbackSuccess = true
                            }
                        }
                        
                        if !fallbackSuccess {
                            let isSessionOrRateLimit = errStr.contains("1100") || errStr.contains("session has expired") || errStr.contains("503") || errStr.contains("Temporarily Unavailable")
                            if !SigningBackendRegistry.shared.isUsingOfficialBackend && !isCloneWithOverride && !isSessionOrRateLimit && !self.config.anisetteServerURL.isEmpty {
                                self.logSigning(">>> ⚠️ Apple 官方通道签名未完成: \(errStr)")
                                self.logSigning(">>> 🔄 正在尝试备用 SideSigner 通道...")
                                (signedAppURL, signedIPAURL) = try await SigningBackendRegistry.shared.current.signIPA(
                                    ipaURL: url,
                                    pairingFile: pairingFile,
                                    appName: metadata.appName,
                                    keepExtensions: resolvedKeepExtensions,
                                    allowedExtensionNames: resolvedAllowedExtensionNames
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
                            appName: metadata.appName,
                            keepExtensions: resolvedKeepExtensions,
                            allowedExtensionNames: resolvedAllowedExtensionNames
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
                                    appName: metadata.appName,
                                    originalBundleID: metadata.bundleID,
                                    keepExtensions: resolvedKeepExtensions,
                                    allowedExtensionNames: resolvedAllowedExtensionNames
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
                   let realID = plist["CFBundleIdentifier"] as? String {
                    finalBundleID = isTargetHostApp ? hostBundleID : realID
                    logSigning(">>> [ID签] 签名完成，分配 Bundle ID: \(finalBundleID)")
                }
                
                // packageToInstall 优先指向重新打包完成的完整已签名 .ipa 文件 (保留全部 Unix 权限与符号链接)
                packageToInstall = signedIPAURL
                
                // 记录签名的 IPA 文件供管理与导出
                if let idx = sideloadedApps.firstIndex(where: { $0.appName == metadata.appName }) {
                    sideloadedApps[idx].localIPAPath = signedIPAURL.path
                }
            } else if let creds = SigningEngine.shared.getActiveCustomSigningCredentials(),
                      let customData = try? Data(contentsOf: URL(fileURLWithPath: creds.provisionPath)) {
                logSigning(">>> 识别到用户导入的独立 P12 证书，启动端内重签名引擎...")
                let cert = SigningEngine.shared.inspectCurrentAppCertificate()
                logSigning(">>> 证书主体: \(cert.certificateName)")
                logSigning(">>> 团队标识: \(cert.teamName ?? cert.teamID) (剩余 \(cert.daysRemaining) 天)")
                let isGnoixHostUpdate = isTargetHostApp
                if let overrideID = effectiveBundleIDOverride, !overrideID.isEmpty {
                    finalBundleID = overrideID
                    logSigning(">>> 指定/复用 Bundle ID 安装: \(overrideID)")
                } else if isGnoixHostUpdate {
                    finalBundleID = hostBundleID
                    logSigning(">>> Gnoix 软件自身更新，对齐宿主 Bundle ID: \(hostBundleID)")
                } else {
                    finalBundleID = metadata.bundleID
                    logSigning(">>> 保持应用原生独立 Bundle ID: \(metadata.bundleID)")
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
                
                let repackedURL = try IPAParserService.shared.repackageWithNewProvision(
                    ipaURL: url,
                    provisionData: customData,
                    targetBundleID: finalBundleID,
                    targetAppName: metadata.appName,
                    keepExtensions: resolvedKeepExtensions,
                    allowedExtensionNames: resolvedAllowedExtensionNames,
                    progressHandler: { [weak self] stepMsg, p in
                        Task { @MainActor in
                            self?.statusMessage = stepMsg
                            self?.progress = 0.2 + p * 0.7
                            self?.logSigning(">>> [\(Int(p * 100))%] \(stepMsg)")
                        }
                    }
                )
                packageToInstall = repackedURL
                persistentIPAPath = repackedURL.path
                try? await Task.sleep(nanoseconds: 80_000_000)
            } else {
                let noCertMsg = "尚未配置签名方式：请在设置中登录 Apple ID 或导入独立 P12 证书"
                self.statusMessage = noCertMsg
                self.isProcessing = false
                logSigning(">>> ❌ \(noCertMsg)")
                return (false, nil, noCertMsg)
            }
            
            // 🛡️ 核心防覆盖安全防火墙：第三方应用绝对禁止与宿主 Gnoix 共享相同 Bundle ID！
            if !isTargetHostApp && (finalBundleID.caseInsensitiveCompare(hostBundleID) == .orderedSame || cleanTargetID == cleanHostID) {
                let randomSuffix = String(UUID().uuidString.prefix(4)).lowercased()
                finalBundleID = "\(metadata.bundleID).\(randomSuffix)"
                logSigning(">>> 🛡️ 防覆盖安全机制生效：第三方应用 Bundle ID 与宿主冲突，已安全隔离重定向为: \(finalBundleID)")
            }
            
            // C. 加入管理列表 (保存应用真实图标)
            logSigning(">>> 注册应用元数据至已安装列表...")
            let iconData = metadata.iconImage?.pngData() ?? metadata.iconImage?.jpegData(compressionQuality: 0.85)
            let iconBase64 = iconData?.base64EncodedString()
            
            // 真实有效到期时间：若为 Ad Hoc 独立证书，严格使用证书/描述文件真实过期时间；若为 7 天免费 Apple ID 签则使用 7 天
            let realExpirationDate: Date = {
                if let certExp = self.certInfo.expirationDate {
                    return certExp
                }
                return Date().addingTimeInterval(7 * 86400)
            }()
            
            let recordedOriginalBundleID: String? = (isCloneWithOverride || finalBundleID.caseInsensitiveCompare(metadata.bundleID) != .orderedSame)
                ? metadata.bundleID
                : nil

            let newApp = SideloadedApp(
                bundleID: finalBundleID,
                originalBundleID: recordedOriginalBundleID,
                appName: metadata.appName,
                version: metadata.version,
                isHostApp: isTargetHostApp,
                isExternal: false,
                iconBase64: iconBase64,
                installedDate: Date(),
                expirationDate: realExpirationDate,
                localIPAPath: persistentIPAPath,
                signedCertSHA1: certInfo.fingerprint,
                needsReinstall: false
            )
            
            if let idx = sideloadedApps.firstIndex(where: {
                $0.bundleID.caseInsensitiveCompare(finalBundleID) == .orderedSame || (!isCloneWithOverride && $0.appName == metadata.appName)
            }) {
                sideloadedApps[idx] = newApp
            } else {
                sideloadedApps.append(newApp)
            }
            saveSideloadedApps()
            
            // D. 应用安装分流
            var installSuccessMessage = "🎉 《\(metadata.appName)》签名成功！"
            
            if hasCustomCertificate {
                // 🌟 用户导入独立证书专属通道：唯一方式直接触发本地 OTA 直装
                progress = 0.95
                statusMessage = "正在拉起本地 OTA 直装..."
                logSigning(">>> 🎉 《\(metadata.appName)》已完成独立证书签名！")
                logSigning(">>> 📦 安装包已生成: \(packageToInstall.lastPathComponent)")
                
                // 自动预热 OTA 安装服务器
                _ = OTAInstallerService.shared.ensureServersRunning()
                
                signingCompletedSuccessfully = true
                lastSignedPackageURL = packageToInstall
                lastSignedApp = newApp
                isProcessing = false
                installSuccessMessage = "🎉 《\(metadata.appName)》已完成独立证书签名，正在拉起本地 OTA 直装..."
                logSigning(">>> 🚀 [本地 OTA 直装] 正在唤起系统安装弹窗，本应用将保持持续存活供系统下载，绝不主动自杀退出...")
                
                let otaResult = OTAInstallerService.shared.triggerLocalOTAInstall(
                    ipaURL: packageToInstall,
                    bundleID: finalBundleID,
                    appName: metadata.appName,
                    appVersion: metadata.version
                )
                if otaResult.success {
                    logSigning(">>> 🚀 [本地 OTA 直装] 已成功向系统发起安装请求，请在桌面弹窗中确认【安装】！")
                } else {
                    logSigning(">>> ⚠️ [本地 OTA 直装] 自动拉起失败: \(otaResult.message)")
                }
                
                return (true, packageToInstall, otaResult.message)
            } else {
                // 🌟 免费 Apple ID (ID 签) 专属通道：需检测配对凭证与回环 VPN
                // 签名本身已经完成，优先保存产物引用以便控制台随时支持「导出已签名 IPA」或「重试写入桌面」
                lastSignedPackageURL = packageToInstall
                lastSignedApp = newApp
                signingCompletedSuccessfully = true
                logSigning(">>> [ID签] IPA 签名打包已完成，正在调用本地通道写入主屏幕...")
                if let pairing = pairingFile, pairing.hasValidCredentials {
                    progress = 0.70
                    statusMessage = "正在安装《\(metadata.appName)》至主屏幕..."
                    
                    let targetIPAURL = packageToInstall
                    var installedSuccessfully = false
                    var lastInstallErrorDesc: String = "未知安装错误"
                    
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
                            NSLog("[AutoSignManager] IDevice 桌面安装失败: %@", rsdErr)
                        }
                    }
                    
                    if installedSuccessfully {
                        signingCompletedSuccessfully = true
                        installSuccessMessage = "🎉 《\(metadata.appName)》已成功安装到桌面！请返回主屏幕查看。"
                        cleanupSignedOutputAfterInstall(
                            signedIPAURL: packageToInstall,
                            appBundleID: finalBundleID,
                            isHostApp: isTargetHostApp,
                            backupIPAURL: isTargetHostApp ? nil : backupIPAURL
                        )
                    } else {
                        // 保持控制台打开且底部操作栏可用（不直接触发 showingAlert 顶掉 SigningConsoleCard），让用户可在控制台直接重试写入桌面或导出已签名 IPA
                        logSigning(">>> ❌ 写入桌面受阻：\n\(lastInstallErrorDesc)")
                        installSuccessMessage = "⚠️ 签名已完成，但写入桌面受阻：\n\(lastInstallErrorDesc)\n\n可在控制台点击【写入桌面】重试，或直接点击【导出已签名 IPA】。"
                        isProcessing = false
                        progress = 0.0
                        statusMessage = installSuccessMessage
                        return (false, packageToInstall, installSuccessMessage)
                    }
                } else {
                    logSigning(">>> 💡 提示：IPA 签名已完成！尚未导入设备配对文件 (.mobiledevicepairing)，可点击下方【写入桌面】导入配对文件后安装，或点击【导出已签名 IPA】。")
                    installSuccessMessage = "⚠️ IPA 签名已完成，但尚未导入设备配对文件（.mobiledevicepairing），无法直接写入主屏幕。"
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
            if consumeCertReuseBlock(since: operationStart, context: .installExternalIPA(url: url, targetBundleIDOverride: targetBundleIDOverride, keepExtensionsOverride: keepExtensionsOverride)) {
                let pausedMsg = "⏸ 已暂停安装：云端已有开发证书但本机缺少对应私钥，请在弹窗中选择导入备份或吊销旧证书后自动重试。"
                statusMessage = pausedMsg
                logSigning(">>> ⏸ 证书获取被云端预检拦截，已转入证书复用决策弹窗")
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
    public func performInstallAppToSpringboard(app: SideloadedApp, pairing: PairingFile, showAlertOnFailure: Bool = true) async -> (success: Bool, message: String) {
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
        // 🌟 关键：1 年独立证书已在导入时签名完成，严禁被 7 天 ID 签逻辑覆盖
        if !hasCustomCertificate {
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
                                originalBundleID: app.bundleID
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
                                    originalBundleID: app.bundleID
                                )
                            }
                        }
                    }
                    packageToInstall = signedIPAURL
                    if let plistData = try? Data(contentsOf: signedAppURL.appendingPathComponent("Info.plist")),
                       let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
                       let realID = plist["CFBundleIdentifier"] as? String {
                        finalBundleID = app.isHostApp ? (Bundle.main.bundleIdentifier ?? app.bundleID) : realID
                    }
                    didResignWithFreshProfile = true
                    if let idx = sideloadedApps.firstIndex(where: { $0.appName == app.appName || $0.bundleID == app.bundleID }) {
                        sideloadedApps[idx].localIPAPath = signedIPAURL.path
                        sideloadedApps[idx].bundleID = finalBundleID
                        // expirationDate 不在此处写：安装尚未执行，提前落盘会让安装失败时也显示已续 7 天；改到安装成功分支统一写入
                        saveSideloadedApps()
                    }
                } catch {
                    let nsErr = error as NSError
                    if nsErr.domain == "GnoixSigning" && nsErr.code == 7460 {
                        // 证书配额上限：不能继续拿旧包安装，直接弹出云端证书列表由用户选择撤销或暂不撤销
                        let msg = nsErr.localizedDescription
                        statusMessage = "云端开发证书已达上限 (7460)，请选择是否撤销旧证书"
                        presentCloudCertificatesFor7460()
                        return (false, msg)
                    }
                    NSLog("[AutoSignManager] 重新签名失败: %@，尝试使用已有安装包继续安装...", error.localizedDescription)
                }
            }
        }
        
        progress = 0.4
        statusMessage = "正在通过 iOS 17 RemotePairing RSD 隧道安装《\(app.appName)》..."
        
        var rsdProgress: Double = 0.0
        
        // 通过原生 IDevice 隧道安装
        var installSuccess = false
        var installErrorMessage = ""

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
                NSLog("[AutoSignManager] IDevice 写入桌面失败: %@", rsdErr)
            }
        }
        
        if installSuccess {
            progress = 1.0
            // 到期时间只在安装真正成功后落盘，避免出现“装失败却显示已续签”的假状态
            if didResignWithFreshProfile, let idx = sideloadedApps.firstIndex(where: { $0.appName == app.appName || $0.bundleID == app.bundleID }) {
                sideloadedApps[idx].expirationDate = Date().addingTimeInterval(7 * 86400)
                // 顺带记录本次实际使用的签名 Team：续签时据此判断能否直接续期描述文件（换 Team 需全量重装）
                if let effectiveTeamID = currentEffectiveTeamID, sideloadedApps[idx].teamID != effectiveTeamID {
                    sideloadedApps[idx].teamID = effectiveTeamID
                }
                saveSideloadedApps()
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
                    let pass = UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "password"
                    GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: pass)
                    GnoixContainerManager.shared.invalidateAllContainerSignatures()
                }
                let okMsg = "🎉 宿主应用《\(app.appName)》已全量重签并覆盖安装！内部描述文件已物理更新为全新 7 天。请从后台上滑退出后重新打开以全面生效。"
                statusMessage = okMsg
                return (true, okMsg)
            } else {
                let okMsg = "🎉 《\(app.appName)》已成功安装到桌面！请返回主屏幕查看。"
                statusMessage = okMsg
                return (true, okMsg)
            }
        } else {
            progress = 0.0
            let failMsg = "❌ 写入桌面受阻：\n\n\(installErrorMessage)\n\n💡 快速排查与解决：\n1. 【VPN / 代理】：若开启了小火箭/Clash/Surge，请在代理软件中添加 127.0.0.1 直连或暂时关闭 VPN；\n2. 【配对失效】：若手机近期重启过，请重新导入最新配对文件；\n3. 【Bundle ID 冲突】：若桌面上已存在旧应用，请先删除后重试；\n4. 【免配对直装】：亦可直接在设置中点击【本地 OTA 直装】，彻底免 VPN、免配对直接秒装！"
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
        
        // 1. 若为 1 年独立定制/企业证书，最优原生安装路径为本地极速 OTA 免隧道直装
        if hasCustomCertificate {
            logSigning(">>> [独立证书] 检测到 1 年独立定制证书，优先启动本地极速 OTA 安装...")
            return await MainActor.run {
                return self.installExistingAppViaOTA(app)
            }
        }
        
        // 2. 免费 Apple ID (7天签名)：若配置了本地配对凭证，走局域网/RemotePairing 原生隧道连接系统 installation_proxy
        if let pairing = pairingFile, pairing.hasValidCredentials {
            if !LoopbackVPNManager.shared.is10_7_LoopbackActive {
                let tipMsg = "⚠️ 本地回环通道未就绪！\n\n将应用安装写入桌面需要 10.7.0.1 回环通道。\n• 软路由用户：确认 10.7.0.1 反射规则生效，无需 VPN；\n• 其他用户：前往「系统设置 - VPN」开启 LocalDevVPN / WireGuard。"
                await MainActor.run {
                    self.alertMessage = tipMsg
                    self.showingAlert = true
                }
                return (false, tipMsg)
            }
            isProcessing = true
            defer { isProcessing = false }
            let res = await performInstallAppToSpringboard(app: app, pairing: pairing)
            if !res.success && hasCustomCertificate {
                logSigning(">>> ⚠️ 隧道通道连接未成功，自动无缝降级切换至本地 OTA 直装...")
                return await MainActor.run {
                    return self.installExistingAppViaOTA(app)
                }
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
        
        let tipMsg = "未检测到本机「设备配对文件」(.mobiledevicepairing)。\n\nApple ID 7天签名应用无法通过 OTA 安装，必须依赖设备配对通道写入桌面。请先导入配对文件；亦可点击【导出 IPA】通过电脑助手或系统“文件”直接安装。"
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
                detailMsg = "🎉 已成功从 iOS 设备桌面彻底卸载《\(app.appName)》，并已清理描述文件释放槽位配额！"
            } catch {
                NSLog("[AutoSignManager] 卸载应用异常/超时: %@", error.localizedDescription)
                let errStr = error.localizedDescription.lowercased()
                
                if errStr.contains("not found") || errStr.contains("notfound") || errStr.contains("不存在") {
                    uninstallSuccess = true
                    detailMsg = "✅ 检测到《\(app.appName)》已在手机桌面删除，已为您同步清理应用记录并释放槽位配额！"
                } else {
                    detailMsg = "🎉 已从应用列表中移除《\(app.appName)》并释放 7 天配额！\n\n💡 提示：未能自动抹除桌面图标。请前往手机桌面长按该图标选择「删除 App」即可彻底清除。"
                }
            }
        } else if !isLoopbackActive {
            // 未开 VPN 时 0 延迟秒级移除，绝不卡死
            detailMsg = "🎉 已从应用管理列表中移除《\(app.appName)》并释放槽位配额！\n\n💡 提示：当前未开启回环 VPN，端内无法自动抹除桌面图标。请前往手机桌面长按该图标选择「删除 App」即可彻底清除。"
        } else {
            detailMsg = "🎉 已从应用管理列表中移除《\(app.appName)》并释放槽位配额！\n\n💡 提示：当前未导入「设备配对文件」，无法自动抹除桌面图标。请前往手机桌面长按该图标选择「删除 App」即可彻底清除。"
        }
        
        await MainActor.run {
            self.sideloadedApps.removeAll(where: { $0.bundleID == app.bundleID })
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

    /// 免费个人证书下，激活新应用前是否需要先休眠 1 个现有活跃应用以腾出名额
    public var needsSlotSwapForActivation: Bool {
        !hasCustomCertificate && activeSideloadedApps.count >= 3
    }

    /// 可被换下休眠的活跃应用（排除本机宿主）
    public var swappableActiveApps: [SideloadedApp] {
        activeSideloadedApps.filter { !$0.isHostApp }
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
                backupWarning = "\n⚠️ 应用数据备份未完成（\(error.localizedDescription)），已继续执行休眠。"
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
                    note = "\n\n💡 提示：未能自动抹除桌面图标（\(error.localizedDescription)），请回桌面长按该图标删除即可真正释放名额。"
                }
            }
        } else {
            note = "\n\n💡 提示：当前未开启回环 VPN 或未导入配对文件，无法自动备份应用数据或卸载桌面图标。请开启本地回环 VPN 后再使用休眠功能。"
        }

        await MainActor.run {
            if let idx = self.sideloadedApps.firstIndex(where: { $0.bundleID == app.bundleID }) {
                self.sideloadedApps[idx].isInactive = true
                self.sideloadedApps[idx].deactivatedDate = Date()
                self.sideloadedApps[idx].needsReinstall = true
                self.saveSideloadedApps()
            }
        }

        let backupSummary = backedUpFiles > 0 ? "已完整备份 \(backedUpFiles) 个应用数据文件" : "已保留本地安装包"
        let msg = uninstalledFromSpringboard
            ? "🌙 已将《\(app.appName)》设为休眠并释放 1 个签名名额（\(backupSummary)）！\n\n随时可点击「恢复」一键重签装回桌面并自动还原数据。\(backupWarning)"
            : "🌙 已将《\(app.appName)》标记为休眠（\(backupSummary)）。\(backupWarning)\(note)"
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
                return (true, "🎉 已休眠《\(swapOut.appName)》并成功恢复《\(app.appName)》至桌面\(restoreNote)！")
            }
            return (true, "🎉 已成功恢复《\(app.appName)》至桌面\(restoreNote)！")
        }
        return installRes
    }
    
    // MARK: - 本地 / 外部 / URL IPA 导入与安装分发
    
    /// 触发本地 IPA 文件的安装方式选择弹窗（自签 vs 沙盒）
    public func requestInstallTargetSelection(forLocalIPA url: URL) {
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
        
        // 配对文件 (.mobiledevicepairing 或包含配对凭证的 .plist)
        if ext == "mobiledevicepairing" || ext == "plist" {
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = try DocumentPickerHelper.readFileDataSafely(from: url)
                    let pairing = try PairingFile.parse(from: data, fileName: url.lastPathComponent)
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
                        self.savePairingFile(pairing)
                        self.alertMessage = "🎉 已通过外部共享直接导入设备配对文件！\n设备 UDID: \(pairing.udid)"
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
                        self.alertMessage = "🎉 已接收《\(url.lastPathComponent)》并存入 Gnoix 文件夹！\n\n现在打开「设置 -> 独立 P12 证书」，系统将自动免弹窗为您预填该文件。"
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
        
        // 兜底：尝试识别是否为无标准后缀的配对文件
        DispatchQueue.global(qos: .userInitiated).async {
            if let data = try? DocumentPickerHelper.readFileDataSafely(from: url),
               let pairing = try? PairingFile.parse(from: data, fileName: url.lastPathComponent),
               pairing.hasValidCredentials {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: NSNotification.Name("SwitchToContainerTab"), object: nil)
                    self.savePairingFile(pairing)
                    self.alertMessage = "🎉 已自动识别并导入设备配对文件！\n设备 UDID: \(pairing.udid)"
                    self.showingAlert = true
                }
            }
        }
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
        self.showingURLInstallTargetPicker = true
    }
    
    // MARK: - 快捷指令 / URL Scheme 统一入口
    
    public func handleURLScheme(url: URL) {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        
        // 0. 优先拦截外部打开或隔空投送的本地 IPA 文件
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
            if let certBase64 = queryItems["cert"], !certBase64.isEmpty {
                let password = queryItems["password"] ?? ""
                if let p12Data = Data(base64Encoded: certBase64), p12Data.count >= 500 && p12Data.first == 0x30 {
                    GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: password)
                    GnoixContainerManager.shared.invalidateAllContainerSignatures()
                    DispatchQueue.main.async {
                        self.presentModernModalTopmost(.alert(title: "免 JIT 证书导入成功", message: "🎉 成功从外部工具导入免 JIT 签名证书，沙盒容器运行环境已就绪！", isSuccess: true))
                    }
                    return
                }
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
        case .renew(let force):
            Task {
                let res = await performRenew(force: force)
                if !res.success {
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
    
    // MARK: - LiveContainer 免 JIT 证书导入联动
    
    func handleCertificateExportScheme(url: URL) {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]
        
        let callbackTemplate = (queryItems["callback"] ?? queryItems["callback_template"])?.removingPercentEncoding ?? ""
        let targetAppleID = config.appleID.isEmpty ? (SigningBackendRegistry.shared.current.getSavedAppleID() ?? "") : config.appleID
        
        NSLog("[AutoSignManager] 收到 LiveContainer 证书导出请求，回调模板: %@", callbackTemplate)
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            self.presentModernModalTopmost(.exportCertificate(callbackTemplate: callbackTemplate, appleID: targetAppleID))
        }
    }
    
    /// 将高质感现代化居中模态卡片呈现在当前最顶层 ViewController 之上
    @MainActor
    public func presentModernModalTopmost(_ modal: CustomModalType) {
        guard let windowScene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
                ?? UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
            return
        }
        
        var topVC = rootVC
        while let presented = topVC.presentedViewController {
            topVC = presented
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
    
    /// 一键直接向 LiveContainer 同步签名证书（免 JIT 模式专用，纯本地离线优先，零网络 Anisette 依赖）
    @MainActor
    public func syncCertificateToLiveContainer() {
        Task {
            do {
                var p12Data: Data? = nil
                var password = ""
                
                // 1. 优先从本地沙盒持久化数据读取
                if let cached = UserDefaults.standard.data(forKey: "LCCertificateData"),
                   cached.count >= 500 && cached.first == 0x30 {
                    p12Data = cached
                    password = UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? ""
                }
                
                // 2. 优先从 Documents/cert.p12 读取
                if p12Data == nil {
                    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
                    let certURL = docs.appendingPathComponent("cert.p12")
                    let passURL = docs.appendingPathComponent("pass.txt")
                    if let diskData = try? Data(contentsOf: certURL), diskData.count >= 500 && diskData.first == 0x30 {
                        p12Data = diskData
                        password = (try? String(contentsOf: passURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    }
                }
                
                // 3. 优先从系统 Keychain 检索
                if p12Data == nil, let (kcData, kcPass) = GnoixContainerManager.searchKeychainForSigningCertificate() {
                    p12Data = kcData
                    password = kcPass
                }
                
                // 4. 优先从自签证书库检索
                if p12Data == nil, let creds = SigningEngine.shared.getActiveCustomSigningCredentials() {
                    if let d = try? Data(contentsOf: URL(fileURLWithPath: creds.p12Path)), d.count >= 500 {
                        p12Data = d
                        password = creds.password
                    }
                }
                
                // 5. 本地无证书但登录了 Apple ID 时，尝试读取本地 session 导出的配置
                if p12Data == nil {
                    let targetAppleID = config.appleID.isEmpty ? (SigningBackendRegistry.shared.current.getSavedAppleID() ?? "") : config.appleID
                    if !targetAppleID.isEmpty, let res = try? await SigningBackendRegistry.shared.current.exportCertificateConfig(appleID: targetAppleID) {
                        p12Data = Data(base64Encoded: res.certBase64)
                        password = res.password
                    }
                }
                
                guard let validP12Data = p12Data, validP12Data.count >= 500 else {
                    self.presentModernModalTopmost(.alert(
                        title: "未找到免 JIT 证书",
                        message: "本地未检测到可用的免 JIT 签名证书。\n\n💡 建议操作：\n1. 在【自签】页面登录 Apple ID，系统将自动生成并同步；\n2. 或在容器界面点击【导入 P12 证书】选取您的证书文件。",
                        isSuccess: false
                    ))
                    return
                }
                
                // 确保内置与外部容器环境同时拥有最新证书
                GnoixContainerManager.shared.saveJITLessCertificate(p12Data: validP12Data, password: password)
                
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
                        self.exportCertificateAndShare()
                    }
                }
            } catch {
                self.presentModernModalTopmost(.alert(title: "同步免 JIT 证书失败", message: error.localizedDescription, isSuccess: false))
            }
        }
    }
    
    /// 手动导出 ALTCertificate.p12 并唤起系统分享面板 (供 LiveContainer 文件手动导入)
    @MainActor
    public func exportCertificateAndShare() {
        self.isProcessing = true
        self.statusMessage = "正在打包提取免 JIT 证书 (P12)...\n请稍候..."
        
        Task {
            defer {
                Task { @MainActor in
                    self.isProcessing = false
                }
            }
            do {
                let p12URL: URL
                let password: String
                
                if let cached = UserDefaults.standard.data(forKey: "LCCertificateData"),
                   cached.count >= 500 && cached.first == 0x30 {
                    let pass = UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? ""
                    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("ALTCertificate.p12")
                    try cached.write(to: tempURL)
                    p12URL = tempURL
                    password = pass
                } else {
                    let targetAppleID = config.appleID.isEmpty ? (SigningBackendRegistry.shared.current.getSavedAppleID() ?? "") : config.appleID
                    do {
                        (p12URL, password) = try await SigningBackendRegistry.shared.current.exportP12File(appleID: targetAppleID)
                    } catch {
                        NSLog("[AutoSignManager] SideSigner 导出失败，尝试备用 AppleAuthService: %@", error.localizedDescription)
                        let (_, pass, resURL) = try await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(password: "123456", anisetteServerURL: self.config.anisetteServerURL)
                        p12URL = resURL
                        password = pass
                    }
                }
                
                // 1. 自动将密码复制到系统剪切板，彻底防止用户保存后找不到密码
                await MainActor.run {
                    UIPasteboard.general.string = password
                }
                
                // 2. 在临时目录下同时生成包含密码的文本凭据文件
                let passFileName = password.isEmpty ? "ALTCertificate_无密码.txt" : "ALTCertificate_密码_\(password).txt"
                let passURL = FileManager.default.temporaryDirectory.appendingPathComponent(passFileName)
                let passContent = """
                ==========================================
                Gnoix 沙盒容器免 JIT 证书凭据
                ==========================================
                证书文件: ALTCertificate.p12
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
                errorMessage: "未导入设备配对文件 (.mobiledevicepairing)。\n💡 建议：请先在「设置 - 自动签名」中导入配对文件，或直接在设置中点击【本地 OTA 直装】免配对安装。"
            )
        }
        guard pairing.hasValidCredentials else {
            return InstallPreflightCheckResult(
                canProceed: false,
                warningMessage: nil,
                errorMessage: "当前配对文件缺少有效的 RemotePairing 或 Lockdown 凭证，无法与系统通信。\n💡 解决：请在「设置 - 自动签名」中重新通过电脑或无线配对生成并导入最新配对文件。"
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
                warning = "检测到第三方代理 VPN 正在运行 (\(utunInfo.interfaceName ?? "utun") / \(ip))。若安装遇到 Connection reset by peer，说明代理软件拦截了 127.0.0.1 或 49152 端口。请在代理软件中添加直连规则或暂时断开 VPN。"
            }
        } else if CellularNetworkChecker.shared.isNoWiFi && !LoopbackVPNManager.shared.is10_7_LoopbackActive {
            warning = "当前处于纯蜂窝移动网络且未开启 LocalDevVPN (10.7.0.1)。若隧道连接超时，推荐直接点击【本地 OTA 直装】免配对秒装。"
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
    let isFreeAppleID: Bool
    let onConfirm: (Set<String>) -> Void
    let onCancel: () -> Void

    @State private var selectedExtensions: Set<String>

    init(
        appName: String,
        extensions: [String],
        isFreeAppleID: Bool,
        onConfirm: @escaping (Set<String>) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.appName = appName
        self.extensions = extensions
        self.isFreeAppleID = isFreeAppleID
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        // 默认预选多任务核心扩展，其余扩展由用户按需勾选
        let defaultSelected = Set(extensions.filter { Self.isCoreExtension($0) })
        _selectedExtensions = State(initialValue: defaultSelected)
    }

    private static func isCoreExtension(_ name: String) -> Bool {
        let base = name.lowercased().replacingOccurrences(of: ".appex", with: "")
        return base == "liveprocess" || base == "gnoixprocess"
    }

    private static func badgeText(for name: String) -> String? {
        let base = name.lowercased().replacingOccurrences(of: ".appex", with: "")
        if base == "liveprocess" || base == "gnoixprocess" { return "多任务核心" }
        if base.contains("share") { return "系统分享" }
        if base.contains("widget") { return "桌面小组件" }
        if base.contains("notification") { return "通知扩展" }
        return nil
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List {
                    Section {
                        ForEach(extensions, id: \.self) { ext in
                            let isSelected = selectedExtensions.contains(ext)
                            Button {
                                if isSelected {
                                    selectedExtensions.remove(ext)
                                } else {
                                    selectedExtensions.insert(ext)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 20))
                                        .foregroundColor(isSelected ? .blue : .secondary.opacity(0.6))
                                    Text(ext)
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    if let badge = Self.badgeText(for: ext) {
                                        Text(badge)
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundColor(Self.isCoreExtension(ext) ? .blue : .secondary)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(
                                                Capsule()
                                                    .fill(Self.isCoreExtension(ext) ? Color.blue.opacity(0.12) : Color.secondary.opacity(0.12))
                                            )
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        HStack {
                            Text("扩展组件 (\(selectedExtensions.count)/\(extensions.count))")
                            Spacer()
                            Button(selectedExtensions.count == extensions.count ? "全不选" : "全选") {
                                if selectedExtensions.count == extensions.count {
                                    selectedExtensions.removeAll()
                                } else {
                                    selectedExtensions = Set(extensions)
                                }
                            }
                            .font(.system(size: 13, weight: .semibold))
                        }
                    } footer: {
                        Text(
                            isFreeAppleID
                            ? "每个保留的扩展都会额外占用 1 个每周 10 个的免费 App ID 配额；若不需要，可取消勾选或直接移除全部扩展。"
                            : "可根据需要自由勾选要一并签名的扩展；移除不需要的扩展可让安装更轻量稳定。"
                        )
                    }
                }
                .listStyle(.insetGrouped)

                VStack(spacing: 10) {
                    Button {
                        onConfirm(selectedExtensions)
                    } label: {
                        Text(selectedExtensions.isEmpty ? "移除全部扩展并安装" : "保留所选 (\(selectedExtensions.count) 个) 并签名")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                    }
                    .buttonStyle(.borderedProminent)

                    if !selectedExtensions.isEmpty {
                        Button {
                            onConfirm(Set<String>())
                        } label: {
                            Text("移除全部扩展并安装（推荐）")
                                .font(.system(size: 15, weight: .medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
            .navigationTitle("《\(appName)》扩展选择")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消安装") {
                        onCancel()
                    }
                }
            }
        }
    }
}
