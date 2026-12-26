import Foundation
import GnoixPluginKit
import SwiftUI

@MainActor
extension AutoSignManager {
    
    // MARK: - Anisette 设备指纹与会话重置 (Reset adi.pb)
    
    public func resetAnisetteFingerprint() -> (success: Bool, message: String) {
        // 1. 清理 Rust / SideInstallerStorage 本地所有残留
        let storageDir = SigningBackendRegistry.shared.current.storageDirectory
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(atPath: storageDir.path) {
            for file in files {
                let filePath = storageDir.appendingPathComponent(file)
                try? fm.removeItem(at: filePath)
            }
        }
        
        // 2. 清除 SecureStore / Keychain 中的会话与 Anisette 设备身份缓存
        SecureStore.removeValue(for: "gnoix_apple_session_token")
        SecureStore.removeValue(for: "gnoix_apple_dsid")
        SecureStore.removeValue(for: "gnoix_apple_id")
        SecureStore.removeValue(for: "gnoix_apple_account_id")
        SecureStore.removeValue(for: "gnoix_apple_account_name")
        SecureStore.removeValue(for: "wftv_apple_session_token")
        SecureStore.removeValue(for: "wftv_apple_dsid")
        SecureStore.removeValue(for: "wftv_apple_id")
        SecureStore.removeValue(for: "wftv_apple_account_id")
        SecureStore.removeValue(for: "wftv_apple_account_name")
        SecureStore.removeValue(for: "adi.pb")
        
        // 清空远程 Anisette V3 的本地 adi.pb 与会话绑定
        AnisetteCredentialStore.shared.reset()
        UserDefaults.standard.removeObject(forKey: "last_successful_auth_server")
        UserDefaults.standard.removeObject(forKey: "custom_mac_unique_id")
        
        // 3. 生成全新的合法 Mac 硬件序列号
        let prefixes = ["C02Y", "C02Z", "C02C", "C02D", "C02F"]
        let randomPrefix = prefixes.randomElement() ?? "C02Y"
        let randomSuffix = String(format: "%04X%04X", arc4random_uniform(0xFFFF), arc4random_uniform(0xFFFF))
        let newSerial = "\(randomPrefix)\(randomSuffix.prefix(8))"
        UserDefaults.standard.set(newSerial, forKey: "custom_mac_serial_no")
        
        // 4. 重置登录态
        self.isLoggedInApple = false
        UserDefaults.standard.set(false, forKey: isLoggedInAppleKey)
        
        let msg = "🎉 Anisette 设备身份与会话缓存 (adi.pb) 已重置！\n\n已分配全新设备特征与序列号: \(newSerial)\n已清除旧会话与风控标记，现在可以重新尝试登录。"
        NSLog("[AutoSignManager] %@", msg)
        return (true, msg)
    }
    
    // MARK: - Anisette 连通性测试
    
    public func testAnisetteConnection() async -> (success: Bool, message: String, latency: Int) {
        let start = CFAbsoluteTimeGetCurrent()
        let serverURL = config.anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serverURL.isEmpty else {
            return (false, "请先填写 Anisette 服务器地址", 0)
        }

        do {
            _ = try await AnisetteClient.shared.testConnection(serverURLString: serverURL)
            let latencyMs = max(1, Int((CFAbsoluteTimeGetCurrent() - start) * 1000))
            return (true, "Anisette 服务器响应正常，成功校验设备指纹", latencyMs)
        } catch {
            let latencyMs = max(1, Int((CFAbsoluteTimeGetCurrent() - start) * 1000))
            return (false, error.localizedDescription, latencyMs)
        }
    }
    
    public func runAnisetteTest() {
        isTestingAnisette = true
        anisetteTestResult = nil
        Task {
            let res = await testAnisetteConnection()
            await MainActor.run {
                self.isTestingAnisette = false
                self.isAnisetteSuccess = res.success
                self.anisetteLatency = res.latency
                self.anisetteTestResult = res.message
            }
        }
    }
    
    // MARK: - 独立 Apple ID 登录流程 (首次一次性授权，后续全自动无感)
    
    public func loginAppleID(appleID: String? = nil, password: String? = nil, completion: ((Bool, String) -> Void)? = nil) {
        guard !isLoggingInApple else {
            NSLog("[AutoSignManager] 正在进行 Apple ID 认证中，忽略重复并发调用")
            return
        }
        let targetAppleID = (appleID ?? config.appleID).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetAppleID.isEmpty else {
            alertMessage = "请先填写 Apple ID 账号邮箱"
            showingAlert = true
            completion?(false, alertMessage)
            return
        }
        let pwd = password ?? SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? applePassword
        guard !pwd.isEmpty else {
            alertMessage = "请先填写 Apple ID 密码"
            showingAlert = true
            completion?(false, alertMessage)
            return
        }
        if config.anisetteMode == .remoteOnly,
           config.anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            alertMessage = "请先填写 Anisette 服务器地址"
            showingAlert = true
            completion?(false, alertMessage)
            return
        }
        
        resetTwoFactorRecoveryState()
        isLoggingInApple = true
        isProcessing = true
        progress = 0.12
        statusMessage = "正在连接 Apple 登录服务…"
        
        print("\n[AutoSignManager] 📱 用户触发 Apple ID 授权登录: \(targetAppleID)")
        Task {
            do {
                try await AppleAuthService.shared.startLogin(
                    appleID: targetAppleID,
                    password: pwd,
                    anisetteServerURL: config.anisetteServerURL,
                    onStatusUpdate: { [weak self] message, stepProgress in
                        Task { @MainActor [weak self] in
                            guard let self, self.isLoggingInApple else { return }
                            self.statusMessage = message
                            if let stepProgress {
                                self.progress = max(self.progress, stepProgress)
                            }
                        }
                    }
                )
                
                try? await Task.sleep(nanoseconds: 350_000_000)
                
                await MainActor.run {
                    self.config.appleID = targetAppleID
                    self.applePassword = pwd
                    SecureStore.set(pwd, for: "gnoix_apple_password")
                    SecureStore.set(targetAppleID, for: "gnoix_apple_id")
                    SecureStore.removeValue(for: "wftv_apple_password")
                    SecureStore.removeValue(for: "wftv_apple_id")
                    self.saveConfig()
                    
                    self.isLoggingInApple = false
                    self.isProcessing = false
                    self.isLoggedInApple = true
                    self.coolingHistoryAppIDs = self.loadActiveCoolingHistoryAppIDs(for: self.config.appleID)
                    UserDefaults.standard.set(true, forKey: self.isLoggedInAppleKey)
                    self.progress = 1.0
                    let msg = "Apple ID 登录成功，已保存开发者会话，正在后台同步账号配额与证书。"
                    self.alertMessage = msg
                    self.showingAlert = true
                    completion?(true, msg)
                }
                _ = await self.fetchAccountAppIDs()
                await self.silentSyncAppleCertificateToContainer()
            } catch AppleAuthService.AuthError.requiresTwoFactor {
                await MainActor.run {
                    self.pendingAppleID = targetAppleID
                    self.pendingPassword = pwd
                    self.isLoggingInApple = false
                    self.isProcessing = false
                    self.progress = 0.5
                    self.statusMessage = "Apple ID 已向您的受信任设备发送 6 位验证码，请输入以完成授权"
                    self.showingTwoFactorInput = true
                    print("📱 [AutoSignManager] 成功捕获 Apple 2FA 挑战，正在弹出验证码输入界面")
                }
            } catch {
                let rawErr = error.localizedDescription
                let lower = rawErr.lowercased()
                let is2FA = lower.contains("two-factor") ||
                            lower.contains("secondaryauth") ||
                            rawErr.contains("验证码") ||
                            rawErr.contains("6位") ||
                            (error as NSError).code == 1004

                if is2FA {
                    await MainActor.run {
                        self.pendingAppleID = targetAppleID
                        self.pendingPassword = pwd
                        self.isLoggingInApple = false
                        self.isProcessing = false
                        self.progress = 0.5
                        self.statusMessage = "Apple ID 已向您的受信任设备发送 6 位验证码，请输入以完成授权"
                        self.showingTwoFactorInput = true
                        print("📱 [AutoSignManager] 成功捕获 Apple 2FA 挑战 (通过描述匹配)，正在弹出验证码输入界面")
                    }
                    return
                }

                await MainActor.run {
                    self.isLoggingInApple = false
                    self.isProcessing = false
                    self.isLoggedInApple = false
                    UserDefaults.standard.set(false, forKey: self.isLoggedInAppleKey)
                    self.pendingAppleID = nil
                    self.pendingPassword = nil
                    
                    print("[AutoSignManager] ❌ 登录流程捕获异常: \(rawErr)")
                    var friendlyMsg = rawErr
                    
                    if rawErr.contains("-29004") {
                        friendlyMsg = "Apple 认证未授权 (-29004)\n\n设备指纹校验未通过或节点未就绪。请前往「容器 → 设置 → Anisette 引擎」切换模式或节点，必要时重置设备身份后重新登录。"
                    } else if rawErr.contains("-80045") {
                        friendlyMsg = "Apple 认证被拒绝 (-80045)\n\n设备特征与当前 Anisette 节点不匹配，或存在旧凭证残留。请前往「容器 → 设置 → Anisette 引擎」切换为「端内优先」或更换节点后重试，切勿短时间连续重试。"
                    } else if rawErr.contains("-80046") {
                        friendlyMsg = "Apple 认证会话不同步 (-80046)\n\nAnisette 凭证失步或 2FA 会话超时。请稍候重试并及时填入系统弹出的 6 位验证码；如反复出现，可在「容器 → 设置 → Anisette 引擎」切换模式或节点。"
                    } else if rawErr.contains("22411") {
                        friendlyMsg = "Apple 认证被拒绝 (22411)\n\n请先在浏览器登录 appleid.apple.com 同意最新条款，或确认账号状态正常后再试。"
                    } else if rawErr.contains("GrandSlam error") {
                        friendlyMsg = "Apple 认证被拒绝\n\n\(rawErr)\n\n若出现 -22406 或 503，通常为多次尝试触发临时风控，建议静置 15~30 分钟或切换网络后再试；也可在「容器 → 设置 → Anisette 引擎」切换模式或节点。"
                    }
                    
                    self.statusMessage = "登录失败: \(rawErr)"
                    self.alertMessage = friendlyMsg
                    self.showingAlert = true
                    completion?(false, rawErr)
                }
            }
        }
    }
    
    /// 自定义更新指定应用的图标 Base64 数据并持久化 (支持 SideloadedApp)
    public func updateAppIcon(for app: SideloadedApp, image: UIImage) {
        updateAppIcon(for: app.bundleID, image: image)
    }
    
    /// 自定义更新指定应用的图标 Base64 数据并持久化
    public func updateAppIcon(for bundleID: String, image: UIImage) {
        let maxDimension: CGFloat = 180
        var scaled = image
        if image.size.width > maxDimension || image.size.height > maxDimension {
            let scale = maxDimension / max(image.size.width, image.size.height)
            let newSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            UIGraphicsBeginImageContextWithOptions(newSize, false, 1.0)
            image.draw(in: CGRect(origin: .zero, size: newSize))
            if let resized = UIGraphicsGetImageFromCurrentImageContext() {
                scaled = resized
            }
            UIGraphicsEndImageContext()
        }
        guard let data = scaled.pngData() ?? scaled.jpegData(compressionQuality: 0.85) else { return }
        let base64 = data.base64EncodedString()
        if let idx = sideloadedApps.firstIndex(where: { $0.bundleID == bundleID }) {
            sideloadedApps[idx].iconBase64 = base64
            saveSideloadedApps()
        }
    }
    
    /// 重置 2FA 短信投递恢复状态
    private func resetTwoFactorRecoveryState() {
        showingTwoFactorSMSRecovery = false
        twoFactorSMSRecoveryMessage = ""
        twoFactorSMSAllowsTrustedDevice = true
        twoFactorSMSAttemptsRemaining = 3
    }

    /// 拉取当前 Apple ID 绑定的受信任手机号列表（供 2FA 弹窗切换短信验证；若为无受信任设备的纯短信账号自动切到 sms 通道，不重复发短信）
    public func loadTwoFactorTrustedPhones() {
        ALTAppleAPI.shared.fetchTrustedPhoneNumbers { [weak self] phones, _ in
            guard let self else { return }
            let rawList = phones ?? []
            let noTrusted = (rawList.first?["noTrustedDevices"] as? NSNumber)?.boolValue ?? false
            let allowsTrusted = (rawList.first?["allowsTrustedDevice"] as? NSNumber)?.boolValue ?? !noTrusted
            let mapped: [(id: Int, display: String)] = rawList.compactMap { dict in
                let pid = (dict["id"] as? NSNumber)?.intValue ?? 1
                let num = (dict["numberWithDialCode"] as? String) ?? "受信任手机号"
                return (id: pid, display: num)
            }
            DispatchQueue.main.async {
                self.twoFactorTrustedPhones = mapped.isEmpty ? [(id: 1, display: "默认受信任手机号")] : mapped
                if let first = self.twoFactorTrustedPhones.first,
                   !self.twoFactorTrustedPhones.contains(where: { $0.id == self.twoFactorSelectedPhoneID }) {
                    self.twoFactorSelectedPhoneID = first.id
                }
                self.twoFactorSMSAllowsTrustedDevice = allowsTrusted && !noTrusted
                if noTrusted {
                    self.twoFactorMethod = "sms"
                }
            }
        }
    }

    /// 切换为短信验证并向指定受信任手机号发送 6 位验证码
    public func requestTwoFactorSMS(phoneID: Int? = nil) {
        guard !isSendingTwoFactorCode else { return }
        let targetID = phoneID ?? twoFactorSelectedPhoneID
        twoFactorSelectedPhoneID = targetID
        showingTwoFactorSMSRecovery = false
        isSendingTwoFactorCode = true
        statusMessage = "正在发送短信验证码..."

        ALTAppleAPI.shared.requestTwoFactorSMS(forPhoneID: targetID, mode: "sms") { [weak self] success, error in
            guard let self else { return }
            DispatchQueue.main.async {
                self.isSendingTwoFactorCode = false
                if success {
                    self.twoFactorMethod = "sms"
                    self.twoFactorCode = ""
                    self.resetTwoFactorRecoveryState()
                    self.statusMessage = "✅ 短信验证码已发送，请输入收到的 6 位数字"
                } else {
                    let nsErr = error as NSError?
                    let info = nsErr?.userInfo ?? [:]
                    let recoverable = (info["ALTAppleAPISMSRecoverable"] as? NSNumber)?.boolValue ?? false
                    let allowsTrusted = (info["ALTAppleAPISMSAllowsTrustedDevice"] as? NSNumber)?.boolValue ?? self.twoFactorSMSAllowsTrustedDevice
                    let remaining = (info["ALTAppleAPISMSAttemptsRemaining"] as? NSNumber)?.intValue ?? 0
                    let httpStatus = (info["ALTAppleAPISMSHTTPStatus"] as? NSNumber)?.intValue ?? 0
                    let msg = error?.localizedDescription ?? "请稍后重试"
                    if recoverable {
                        self.twoFactorSMSAllowsTrustedDevice = allowsTrusted
                        self.twoFactorSMSAttemptsRemaining = remaining
                        self.twoFactorSMSRecoveryMessage = httpStatus > 0
                            ? "短信发送失败（HTTP \(httpStatus)）：\(msg)"
                            : "短信发送失败：\(msg)"
                        self.statusMessage = "⚠️ 短信发送失败，请重新选择手机号或改用受信任设备"
                        self.showingTwoFactorSMSRecovery = true
                    } else {
                        self.statusMessage = "⚠️ 短信发送失败：\(msg)"
                    }
                }
            }
        }
    }

    /// 短信投递失败后重试指定手机号
    public func retryTwoFactorSMSAfterRecovery(phoneID: Int) {
        guard twoFactorSMSAttemptsRemaining > 0 else {
            showingTwoFactorSMSRecovery = false
            return
        }
        showingTwoFactorSMSRecovery = false
        requestTwoFactorSMS(phoneID: phoneID)
    }

    /// 短信投递失败后切换回受信任设备弹窗验证
    public func switchToTrustedDeviceAfterSMSFailure() {
        showingTwoFactorSMSRecovery = false
        resendTrustedDeviceTwoFactor()
    }

    /// 取消本次短信投递恢复选择
    public func cancelTwoFactorSMSRecovery() {
        showingTwoFactorSMSRecovery = false
    }

    /// 切换回受信任设备弹窗并重新推送 6 位验证码
    public func resendTrustedDeviceTwoFactor() {
        guard !isSendingTwoFactorCode else { return }
        isSendingTwoFactorCode = true
        statusMessage = "正在重新向受信任设备推送验证码..."

        ALTAppleAPI.shared.resendTrustedDeviceTwoFactorCode { [weak self] success, error in
            guard let self else { return }
            DispatchQueue.main.async {
                self.isSendingTwoFactorCode = false
                if success {
                    self.twoFactorMethod = "trusteddevice"
                    self.twoFactorCode = ""
                    self.resetTwoFactorRecoveryState()
                    self.statusMessage = "✅ 已重新推送至受信任设备弹窗"
                } else {
                    self.statusMessage = "⚠️ 弹窗推送失败：\(error?.localizedDescription ?? "可改用短信验证")"
                }
            }
        }
    }

    public func submitTwoFactorCode() {
        guard !isProcessing else {
            NSLog("[AutoSignManager] ⚠️ 正在提交验证码中，忽略重复并发调用")
            return
        }
        let cleanCode = twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanCode.count == 6 else { return }
        NSLog("[AutoSignManager] 📱 正在提交 6 位双重认证验证码")
        
        isProcessing = true
        progress = 0.5
        statusMessage = "正在校验 6 位验证码…"
        
        if SigningBackendRegistry.shared.current.isWaitingForTwoFactor {
            print("📱 [AutoSignManager] 正在向 SideSignerService (Rust) 提供 2FA 验证码...")
            SigningBackendRegistry.shared.current.provideTwoFactorCode(cleanCode)
            showingTwoFactorInput = false
            twoFactorCode = ""
            isProcessing = false
            return
        }
        
        Task {
            do {
                try await AppleAuthService.shared.completeLoginWithTwoFactor(code: cleanCode)
                try? await Task.sleep(nanoseconds: 350_000_000)
                await MainActor.run {
                    if let pid = self.pendingAppleID, !pid.isEmpty {
                        self.config.appleID = pid
                        self.applePassword = self.pendingPassword ?? ""
                        SecureStore.set(self.applePassword, for: "gnoix_apple_password")
                        SecureStore.set(pid, for: "gnoix_apple_id")
                        SecureStore.removeValue(for: "wftv_apple_password")
                        SecureStore.removeValue(for: "wftv_apple_id")
                        self.saveConfig()
                    }
                    self.pendingAppleID = nil
                    self.pendingPassword = nil
                    self.isProcessing = false
                    self.isLoggedInApple = true
                    self.coolingHistoryAppIDs = self.loadActiveCoolingHistoryAppIDs(for: self.config.appleID)
                    UserDefaults.standard.set(true, forKey: self.isLoggedInAppleKey)
                    self.showingTwoFactorInput = false
                    self.twoFactorCode = ""
                    self.resetTwoFactorRecoveryState()
                    self.progress = 1.0
                    self.alertMessage = "双重认证通过，已保存开发者会话，正在后台同步账号配额与证书。"
                    self.showingAlert = true
                }
                _ = await self.fetchAccountAppIDs()
                await self.silentSyncAppleCertificateToContainer()
            } catch {
                print("❌ [AutoSignManager] 2FA 验证提交失败: \(error.localizedDescription)")
                let rawErr = error.localizedDescription
                let lower = rawErr.lowercased()
                let is2FA = (error as? AppleAuthService.AuthError).map { if case .requiresTwoFactor = $0 { return true } else { return false } } ?? (rawErr.contains("验证码") || rawErr.contains("6位") || lower.contains("two-factor") || lower.contains("secondaryauth"))
                
                await MainActor.run {
                    self.isProcessing = false
                    self.twoFactorCode = ""
                    
                    if rawErr.contains("不正确") || (error as NSError).code == 19 {
                        // 苹果判定验证码错误：本次 2FA 上下文已结束，继续提交只会报“认证上下文已过期”。
                        // 用保存的账号密码重新走一次登录，让苹果下发一枚全新的验证码。
                        self.statusMessage = "验证码不正确，正在重新获取新的验证码..."
                        self.showingTwoFactorInput = true
                        if let aid = self.pendingAppleID, let pwd = self.pendingPassword {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                                self?.loginAppleID(appleID: aid, password: pwd) { _, _ in }
                            }
                        } else {
                            self.showingTwoFactorInput = false
                            self.alertMessage = "验证码不正确，请重新点击「登录 Apple ID」获取新的验证码。"
                            self.showingAlert = true
                        }
                        UINotificationFeedbackGenerator().notificationOccurred(.warning)
                    } else if is2FA {
                        // 🌟 核心优化：若是验证码失效、超时或苹果要求刷新输入，绝不打回登录首页，保持在 2FA 输入框！
                        self.statusMessage = "⚠️ 上一个验证码已失效或超时，请输入受信任设备收到的最新 6 位数字"
                        self.showingTwoFactorInput = true
                        UINotificationFeedbackGenerator().notificationOccurred(.warning)
                    } else {
                        self.pendingAppleID = nil
                        self.pendingPassword = nil
                        self.isLoggedInApple = false
                        UserDefaults.standard.set(false, forKey: self.isLoggedInAppleKey)
                        self.showingTwoFactorInput = false
                        self.alertMessage = "验证失败: \(error.localizedDescription)"
                        self.showingAlert = true
                    }
                }
            }
        }
    }
    
    public func cancelTwoFactor() {
        if SigningBackendRegistry.shared.current.isWaitingForTwoFactor {
            SigningBackendRegistry.shared.current.cancelTwoFactor()
        }
        AppleAuthService.shared.cancelTwoFactor()
        pendingAppleID = nil
        pendingPassword = nil
        showingTwoFactorInput = false
        twoFactorCode = ""
        resetTwoFactorRecoveryState()
        isProcessing = false
    }
    
    public func logoutAppleID() {
        let oldID = config.appleID
        SigningBackendRegistry.shared.current.logout(appleID: oldID)
        SigningBackendRegistry.shared.current.logout(appleID: "")
        AppleAuthService.shared.logout()
        SecureStore.removeValue(for: "gnoix_apple_password")
        SecureStore.removeValue(for: "gnoix_apple_id")
        SecureStore.removeValue(for: "gnoix_apple_session_token")
        SecureStore.removeValue(for: "wftv_apple_password")
        SecureStore.removeValue(for: "wftv_apple_id")
        SecureStore.removeValue(for: "wftv_apple_session_token")
        applePassword = ""
        config.appleID = ""
        resetTwoFactorRecoveryState()
        saveConfig()
        isLoggedInApple = false
        UserDefaults.standard.set(false, forKey: isLoggedInAppleKey)
        registeredAppIDs = []
        coolingHistoryAppIDs = []
        appIDAvailableQuantity = nil
        appIDMaxQuantity = 10
        UserDefaults.standard.removeObject(forKey: "gnoix_appid_avail_qty_v1")
        UserDefaults.standard.removeObject(forKey: "gnoix_appid_max_qty_v1")
        alertMessage = "已退出 Apple ID"
        showingAlert = true
    }
    
    /// 后台静默同步 Apple ID 开发证书至内置沙盒容器 (免去用户手动点击“同步至容器免 JIT”)
    public func silentSyncAppleCertificateToContainer() async {
        // 仅当宿主本身为分发证书直签模式时跳过 Apple ID 容器同步；ID 签名宿主即使导入了独立 P12 也要保留沙盒免 JIT 证书同步
        guard !isAdHocDirectSignMode else { return }
        let operationStart = Date()
        do {
            let randomP12Pass = GnoixContainerManager.getOrCreateRandomJITLessPassword()
            let (p12Data, p12Password, _) = try await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(
                password: randomP12Pass,
                anisetteServerURL: config.anisetteServerURL
            )
            if p12Data.count >= 500 {
                let (p12TeamID, _, p12SHA1) = GnoixContainerManager.getP12CertificateInfo(p12Data: p12Data, password: p12Password)
                let (hostTeamID, hostCertItems, _) = GnoixContainerManager.getHostProvisioningProfileDetails()
                let hostSHA1Set = Set(hostCertItems.map { $0.sha1.lowercased() })
                let p12SHA1Lower = p12SHA1?.lowercased() ?? ""

                GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: p12Password)
                if !p12SHA1Lower.isEmpty && hostSHA1Set.contains(p12SHA1Lower) {
                    GnoixContainerManager.shared.invalidateAllContainerSignatures()
                    NSLog("[AutoSignManager] ✅ 已在后台自动静默同步 Apple ID 开发证书至内置沙盒容器 (免 JIT 已就绪)")
                } else {
                    // 宿主描述文件暂未包含该新证书时，先不盲目清空已有容器签名；
                    // 若同 Team 且已具备配对文件，直接尝试 50ms 轻同步描述文件（免整包重签宿主）。
                    let isSameTeam = (hostTeamID?.isEmpty == false && p12TeamID?.isEmpty == false)
                        ? (hostTeamID!.caseInsensitiveCompare(p12TeamID!) == .orderedSame)
                        : false
                    if isSameTeam, let pairing = pairingFile, pairing.hasValidCredentials {
                        let syncRes = await lightweightSyncHostProfileForCertMatch(targetCertSHA1: p12SHA1Lower)
                        if syncRes.success {
                            NSLog("[AutoSignManager] 🎉 登录后已通过轻同步对齐宿主描述文件（免重签宿主）")
                        } else {
                            NSLog("[AutoSignManager] ℹ️ 登录后自动轻同步未完成 (%@)，保留现有容器签名待用户处理", syncRes.message)
                        }
                    } else {
                        NSLog("[AutoSignManager] ℹ️ 新证书已保存至沙盒，待导入配对文件轻同步或重签宿主后生效")
                    }
                }
            }
        } catch {
            let errStr = error.localizedDescription
            NSLog("[AutoSignManager] ⚠️ 后台静默同步容器证书暂未完成 (将在首次签名时自动补齐): %@", errStr)
            let is7460 = errStr.contains("7460")
                || errStr.contains("3250")
                || errStr.lowercased().contains("maximum number of certificates")
            if is7460 {
                // 统一走 BariStore 式单张撤销决策，撤销后自动重试证书同步
                if consumeCertReuseBlock(
                    since: operationStart,
                    context: .syncAppleCertificateToContainer,
                    fallbackMessage: errStr
                ) {
                    statusMessage = "⏸ 证书同步遇到 7460，请选择要撤销的证书后自动继续。"
                    return
                }
                alertMessage = "同步 Apple ID 证书未完成：\(errStr)"
                showingAlert = true
            }
        }
    }
    
    /// 手动撤销云端已占用的开发证书 (释放 7460 限制)
    public func revokeCloudCertificates() {
        guard isLoggedInApple && !config.appleID.isEmpty else {
            alertMessage = "请先在上方登录 Apple ID"
            showingAlert = true
            return
        }
        isProcessing = true
        statusMessage = "正在向苹果服务器请求撤销已占用的开发证书..."
        Task {
            do {
                let count = try await AppleAuthService.shared.revokeAllDevelopmentCertificates(anisetteServerURL: config.anisetteServerURL)
                await MainActor.run {
                    self.isProcessing = false
                    self.alertMessage = "🎉 成功撤销 \(count) 个云端开发证书！旧证书限制已解除，现在可以重新签名安装应用。"
                    self.showingAlert = true
                }
            } catch {
                await MainActor.run {
                    self.isProcessing = false
                    self.alertMessage = "撤销失败: \(error.localizedDescription)"
                    self.showingAlert = true
                }
            }
        }
    }
    
    /// 彻底清理本地所有 Anisette 硬件指纹缓存并重置状态 (针对 -80045 或切换服务器后必备)
    public func resetAnisetteState() {
        SigningBackendRegistry.shared.current.resetAnisetteState()
        AppleAuthService.shared.logout()
        isLoggedInApple = false
        UserDefaults.standard.set(false, forKey: isLoggedInAppleKey)
        Task {
            await OnDeviceAnisetteProvider.shared.resetIdentity()
        }
        alertMessage = "已彻底重置本地 adi.pb、设备身份、会话缓存与 Keychain 状态，可重新尝试认证。"
        showingAlert = true
    }
}
