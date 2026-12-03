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
        if config.anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            alertMessage = "请先填写 Anisette 服务器地址"
            showingAlert = true
            completion?(false, alertMessage)
            return
        }
        
        isLoggingInApple = true
        isProcessing = true
        progress = 0.2
        statusMessage = "正在连接苹果服务器并进行开发者签名认证..."
        
        print("\n[AutoSignManager] 📱 用户触发 Apple ID 授权登录: \(targetAppleID)")
        Task {
            do {
                try await AppleAuthService.shared.startLogin(
                    appleID: targetAppleID,
                    password: pwd,
                    anisetteServerURL: config.anisetteServerURL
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
                    let msg = "🎉 Apple ID 认证成功！已建立开发者签名会话，并自动为您同步配置沙盒容器免 JIT 证书。"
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
                        friendlyMsg = "Apple 认证环境未授权 (-29004)\n\n【成因分析】:\n当前 Apple ID 命中苹果设备合法性校验，或 Anisette 节点未完成 V3 设备激活。\n\n💡 解决建议：\n1. 切换至其他可用的 Anisette 服务器节点 (例如 https://new.ani.sidestore.io)；\n2. 点击「重置指纹」后重新登录，留意系统弹出的 6 位验证码推送。"
                    } else if rawErr.contains("-80045") {
                        friendlyMsg = "Apple 认证被拒绝 (-80045)\n\n【成因分析】:\n客户端 Client-Info / User-Agent 与当前 Anisette 节点特征不匹配，或残留旧指纹缓存。\n\n💡 解决建议：\n1. 点击下方「自动获取节点特征」按钮，自动对齐特征；\n2. 点击「重置缓存」清理本地旧指纹残留；\n3. 推荐使用专用穿透服务器 (https://ani3.stikstore.app) 获得最佳稳定性；\n4. 切勿连续频繁点击重试，避免被苹果锁定 IP。"
                    } else if rawErr.contains("-80046") {
                        friendlyMsg = "Apple 认证会话不同步 (-80046)\n\n【成因分析】:\nAnisette 机器凭证状态与 Apple 服务器临时失步，或 2FA 会话超时。\n\n💡 解决建议：\n1. 推荐使用专用穿透服务器 (https://ani3.stikstore.app) 稳定直登；\n2. 留意屏幕弹出的官方「Apple ID 登录请求」验证码并填入；\n3. 切勿频繁清空重置设备缓存，保持机器凭据稳定。"
                    } else if rawErr.contains("22411") {
                        friendlyMsg = "Apple 认证被拒绝 (22411)\n\n原因: 客户端设备类型未被授权，或存在未同意的 Apple ID 协议条款。\n💡 解决建议: 请先在浏览器登录 appleid.apple.com 同意最新条款后重试。"
                    } else if rawErr.contains("GrandSlam error") {
                        friendlyMsg = "Apple 认证被拒绝\n\n【服务端原始报错】:\n\(rawErr)\n\n💡 排查建议：\n1. 若包含 -22406 或 503，通常为多次失败触发苹果临时安全风控，需静置 15~30 分钟或切换手机 4G/5G 热点；\n2. 自建 Anisette 容器可尝试重启/重建容器以刷新硬件设备指纹；\n3. 亦可在界面切换其他官方或备用节点重试。"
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
    
    /// 拉取当前 Apple ID 绑定的受信任手机号列表（供 2FA 弹窗切换短信验证；若为无受信任设备的纯短信账号自动切到 sms 通道，不重复发短信）
    public func loadTwoFactorTrustedPhones() {
        ALTAppleAPI.shared.fetchTrustedPhoneNumbers { [weak self] phones, _ in
            guard let self else { return }
            let rawList = phones ?? []
            let noTrusted = (rawList.first?["noTrustedDevices"] as? NSNumber)?.boolValue ?? false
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
        isSendingTwoFactorCode = true
        statusMessage = "正在发送短信验证码..."

        ALTAppleAPI.shared.requestTwoFactorSMS(forPhoneID: targetID, mode: "sms") { [weak self] success, error in
            guard let self else { return }
            DispatchQueue.main.async {
                self.isSendingTwoFactorCode = false
                if success {
                    self.twoFactorMethod = "sms"
                    self.twoFactorCode = ""
                    self.statusMessage = "✅ 短信验证码已发送，请输入收到的 6 位数字"
                } else {
                    self.statusMessage = "⚠️ 短信发送失败：\(error?.localizedDescription ?? "请稍后重试")"
                }
            }
        }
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
        print("📱 [AutoSignManager] 用户提交 2FA 验证码: \(cleanCode)")
        NSLog("[AutoSignManager] 📱 用户提交 2FA 验证码: %@", cleanCode)
        
        isProcessing = true
        progress = 0.5
        statusMessage = "正在提交 6 位验证码..."
        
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
                    self.progress = 1.0
                    self.alertMessage = "🎉 验证成功！已持久化保存开发者会话，并自动为您同步配置沙盒容器免 JIT 证书。"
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
        pendingAppleID = nil
        pendingPassword = nil
        showingTwoFactorInput = false
        twoFactorCode = ""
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
        // 若用户已配置独立 P12 证书，优先尊重独立证书，不覆盖
        guard !hasCustomCertificate else { return }
        do {
            let randomP12Pass = GnoixContainerManager.getOrCreateRandomJITLessPassword()
            let (p12Data, p12Password, _) = try await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(
                password: randomP12Pass,
                anisetteServerURL: config.anisetteServerURL
            )
            if p12Data.count >= 500 {
                GnoixContainerManager.shared.saveJITLessCertificate(p12Data: p12Data, password: p12Password)
                GnoixContainerManager.shared.invalidateAllContainerSignatures()
                NSLog("[AutoSignManager] ✅ 已在后台自动静默同步 Apple ID 开发证书至内置沙盒容器 (免 JIT 已就绪)")
            }
        } catch {
            let errStr = error.localizedDescription
            NSLog("[AutoSignManager] ⚠️ 后台静默同步容器证书暂未完成 (将在首次签名时自动补齐): %@", errStr)
            let is7460 = errStr.contains("7460")
                || errStr.contains("3250")
                || errStr.contains("Maximum number of certificates")
                || errStr.contains("云端已存在活跃的开发证书")
            if is7460 {
                await MainActor.run {
                    self.presentCloudCertificatesFor7460(
                        reason: "登录成功，但检测到云端开发证书已达上限 (7460)。请在下方查看现有云端证书，自行选择撤销哪一张以生成本机新证书，或点击右上角「暂不撤销」。"
                    )
                }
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
        alertMessage = "已彻底重置本地 adi.pb、设备身份、会话缓存与 Keychain 状态，可重新尝试认证。"
        showingAlert = true
    }
}
