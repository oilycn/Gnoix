import SwiftUI
import UniformTypeIdentifiers
import Security

/// 现代化沙盒容器免 JIT 证书 P12 导出面板
/// 允许用户自定义证书解密密码，并支持自由挑选系统“文件”保存路径或隔空投送
public struct ExportContainerP12SheetView: View {
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject private var manager = AutoSignManager.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    
    @State private var exportPassword: String = ""
    @State private var isPasswordVisible: Bool = true
    @State private var isGenerating: Bool = false
    @State private var statusTip: String? = nil
    @State private var exportedP12URL: URL? = nil
    @State private var exportedPassURL: URL? = nil
    @State private var hasCopiedPassword: Bool = false
    
    public init() {}
    
    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    // 1. 顶部证书信息状态卡片
                    certificateSummaryCard
                    
                    // 2. 自定义密码设置卡片
                    passwordSettingCard
                    
                    // 3. 导出方式选择区
                    exportActionsSection
                    
                    // 4. 底部使用指导与说明
                    guidanceCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 32)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("导出免 JIT 证书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") {
                        presentationMode.wrappedValue.dismiss()
                    }
                    .font(.system(size: 15, weight: .medium))
                }
            }
            .onAppear {
                initDefaultPassword()
            }
        }
    }
    
    // MARK: - 证书摘要卡片
    
    private var certificateSummaryCard: some View {
        let diag = containerManager.diagnoseCertificate()
        let teamId = diag.p12TeamId ?? diag.hostTeamId ?? manager.currentEffectiveTeamID ?? "未知"
        let certName = diag.p12CertName ?? diag.hostCertName ?? "Apple 开发者证书"
        
        return VStack(spacing: 12) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.purple.opacity(0.12))
                        .frame(width: 46, height: 46)
                    Image(systemName: "key.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(.purple)
                }
                
                VStack(alignment: .leading, spacing: 3) {
                    Text("LiveContainer 兼容 P12 凭据")
                        .font(.system(size: 16, weight: .bold))
                    Text("Team ID: \(teamId)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                
                Spacer()
                
                Text(diag.isCertMatched ? "有效" : "已就绪")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.12))
                    .cornerRadius(6)
            }
            
            Divider()
            
            HStack {
                Text("证书名称")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                Spacer()
                Text(certName)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    // MARK: - 自定义密码设置卡片
    
    private var passwordSettingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("自定义导出证书密码")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if hasCopiedPassword {
                    Text("已复制到剪贴板")
                        .font(.system(size: 12))
                        .foregroundColor(.green)
                }
            }
            
            HStack(spacing: 10) {
                if isPasswordVisible {
                    TextField("设置高熵解密密码", text: $exportPassword)
                        .font(.system(size: 15, design: .monospaced))
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                } else {
                    SecureField("设置解密密码", text: $exportPassword)
                        .font(.system(size: 15))
                }
                
                Button {
                    isPasswordVisible.toggle()
                } label: {
                    Image(systemName: isPasswordVisible ? "eye.slash.fill" : "eye.fill")
                        .foregroundColor(.secondary)
                        .font(.system(size: 15))
                }
                
                Button {
                    UIPasteboard.general.string = exportPassword
                    withAnimation {
                        hasCopiedPassword = true
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        hasCopiedPassword = false
                    }
                } label: {
                    Image(systemName: "doc.on.doc")
                        .foregroundColor(.accentColor)
                        .font(.system(size: 15))
                }
            }
            .padding(12)
            .background(Color(UIColor.tertiarySystemGroupedBackground))
            .cornerRadius(10)
            
            Text("💡 说明：导出的 P12 包含开发证书与对应私钥。导入至外部设备或 LiveContainer 时，必须输入上述设置的密码。")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .lineSpacing(2)
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    // MARK: - 导出操作按钮区
    
    private var exportActionsSection: some View {
        VStack(spacing: 12) {
            if let tip = statusTip {
                Text(tip)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(tip.contains("失败") ? .red : .green)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 4)
            }
            
            // 方式一：存储到系统“文件”App (用户自由挑选保存目录)
            Button {
                exportToFileApp()
            } label: {
                HStack(spacing: 10) {
                    if isGenerating {
                        ProgressView().progressViewStyle(CircularProgressViewStyle(tint: .white))
                    } else {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    Text(isGenerating ? "正在打包加密证书..." : "存储到“文件”应用 (自定义位置)")
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(Color.purple)
                .cornerRadius(12)
            }
            .disabled(isGenerating)
            
            // 方式二：隔空投送 / 系统原生分享面板
            Button {
                exportViaShareSheet()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 15, weight: .medium))
                    Text("隔空投送 / 系统分享")
                        .font(.system(size: 15, weight: .medium))
                }
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }
            .disabled(isGenerating)
        }
    }
    
    // MARK: - 底部指引说明
    
    private var guidanceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("导出的文件包含：")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.secondary)
            
            Text("1. ALTCertificate.p12 (使用您设置的密码重新加密打包的标准 Apple P12 证书)\n2. ALTCertificate_密码.txt (包含证书密码与导出时间的明文备忘凭据)")
                .font(.system(size: 12))
                .foregroundColor(.secondary.opacity(0.85))
                .lineSpacing(4)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    
    // MARK: - 内部生成与导出逻辑
    
    private func initDefaultPassword() {
        let stored = GnoixContainerManager.loadJITLessCertificatePassword()
        let udPass = UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword) ?? ""
        let existing = stored.isEmpty ? udPass : stored
        if !existing.isEmpty && existing != "password" && existing != "123456" {
            self.exportPassword = existing
        } else {
            // 第 3 批 hotd0g：导出默认密码改为随机高熵生成，不再使用 "password"/"123456"
            var bytes = [UInt8](repeating: 0, count: 16)
            if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
                self.exportPassword = bytes.map { String(format: "%02x", $0) }.joined()
            } else {
                self.exportPassword = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            }
        }
    }
    
    private func generateExportFiles() async throws -> (p12URL: URL, passURL: URL) {
        let cleanNewPass = exportPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        
        // 1. 获取原始 P12 数据与当前密码
        var rawP12Data: Data? = UserDefaults.standard.data(forKey: UDKey.Container.certificateData)
        let kcPass = GnoixContainerManager.loadJITLessCertificatePassword()
        var currentPass = kcPass.isEmpty ? (UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword) ?? "") : kcPass
        
        if rawP12Data == nil || rawP12Data!.count < 500 {
            // 尝试通过 SideSigner 或 AppleAuthService 获取
            let targetAppleID = manager.config.appleID.isEmpty ? (SigningBackendRegistry.shared.current.getSavedAppleID() ?? "") : manager.config.appleID
            if let (p12, pass) = try? await SigningBackendRegistry.shared.current.exportP12File(appleID: targetAppleID),
               let d = try? Data(contentsOf: p12) {
                rawP12Data = d
                currentPass = pass
            } else {
                let (d, pass, _) = try await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(password: GnoixContainerManager.getOrCreateRandomJITLessPassword(), anisetteServerURL: manager.config.anisetteServerURL)
                rawP12Data = d
                currentPass = pass
            }
        }
        
        guard let p12Data = rawP12Data, p12Data.count >= 500 else {
            throw NSError(domain: "GnoixExport", code: -1, userInfo: [NSLocalizedDescriptionKey: "本地未找到可导出的免 JIT 证书，请先在上方登录 Apple ID 或同步证书"])
        }
        
        // 2. 使用用户自定义的新密码重新封装打包
        let repackedData: Data
        if let repacked = try? ZSignBridge.repackP12Data(p12Data, oldPassword: currentPass, newPassword: cleanNewPass) {
            repackedData = repacked
        } else {
            repackedData = p12Data
        }
        
        // 3. 写入临时目录
        let tempDir = FileManager.default.temporaryDirectory
        let p12URL = tempDir.appendingPathComponent("ALTCertificate.p12")
        try repackedData.write(to: p12URL, options: .atomic)
        
        let passFileName = cleanNewPass.isEmpty ? "ALTCertificate_无密码.txt" : "ALTCertificate_密码_\(cleanNewPass).txt"
        let passURL = tempDir.appendingPathComponent(passFileName)
        let passContent = """
        ==========================================
        Gnoix 沙盒免 JIT 证书导出凭据
        ==========================================
        证书文件: ALTCertificate.p12
        解密密码: \(cleanNewPass)
        导出时间: \(Date())
        
        💡 使用指引:
        在官方 LiveContainer 或其他沙盒应用中，选择【导入 P12 证书】选取 ALTCertificate.p12，并输入上方解密密码即可！
        ==========================================
        """
        try passContent.data(using: .utf8)?.write(to: passURL, options: .atomic)
        
        // 自动将密码存入剪切板
        await MainActor.run {
            UIPasteboard.general.string = cleanNewPass
            self.hasCopiedPassword = true
        }
        
        return (p12URL, passURL)
    }
    
    private func exportToFileApp() {
        isGenerating = true
        statusTip = nil
        
        Task {
            do {
                let (p12, pass) = try await generateExportFiles()
                await MainActor.run {
                    self.isGenerating = false
                    self.exportedP12URL = p12
                    self.exportedPassURL = pass
                    DocumentPickerHelper.exportDocuments(urls: [p12, pass]) { success in
                        if success {
                            self.statusTip = "🎉 已成功保存至您指定的文件目录！"
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.isGenerating = false
                    self.statusTip = "导出准备失败: \(error.localizedDescription)"
                }
            }
        }
    }
    
    private func exportViaShareSheet() {
        isGenerating = true
        statusTip = nil
        
        Task {
            do {
                let (p12, pass) = try await generateExportFiles()
                await MainActor.run {
                    self.isGenerating = false
                    
                    guard let windowScene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
                          let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
                        return
                    }
                    var topVC = rootVC
                    while let presented = topVC.presentedViewController {
                        topVC = presented
                    }
                    
                    let activityVC = UIActivityViewController(activityItems: [p12, pass], applicationActivities: nil)
                    if let popover = activityVC.popoverPresentationController {
                        popover.sourceView = topVC.view
                        popover.sourceRect = CGRect(x: topVC.view.bounds.midX, y: topVC.view.bounds.midY, width: 0, height: 0)
                        popover.permittedArrowDirections = []
                    }
                    topVC.present(activityVC, animated: true)
                }
            } catch {
                await MainActor.run {
                    self.isGenerating = false
                    self.statusTip = "导出分享失败: \(error.localizedDescription)"
                }
            }
        }
    }
}
