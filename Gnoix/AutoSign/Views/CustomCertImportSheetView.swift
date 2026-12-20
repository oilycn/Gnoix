import SwiftUI
import UniformTypeIdentifiers

/// 本地独立 P12 证书与描述文件管理与导入弹窗
public struct CustomCertImportSheetView: View {
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject var manager = AutoSignManager.shared
    
    @State private var p12Data: Data? = nil
    @State private var p12FileName: String = ""
    @State private var p12Password: String = ""
    @State private var provisionData: Data? = nil
    @State private var provisionFileName: String = ""
    @State private var proxyExtProvisionData: Data? = nil
    @State private var proxyExtProvisionFileName: String = ""
    @State private var showOptionalProxyProvision: Bool = false
    
    @State private var isProcessing: Bool = false
    @State private var errorMessage: String? = nil
    @State private var successMessage: String? = nil
    
    public init() {}
    
    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if manager.hasCustomCertificate {
                        VStack(spacing: 0) {
                            HStack {
                                Text("证书")
                                    .font(.system(size: 14))
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text(manager.certInfo.certificateName)
                                    .font(.system(size: 14, weight: .medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                            
                            Divider()
                                .padding(.leading, 16)
                            
                            HStack {
                                Text("剩余")
                                    .font(.system(size: 14))
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text("\(max(0, manager.certInfo.daysRemaining))天")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(manager.certInfo.daysRemaining > 3 ? .primary : .orange)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                            
                            Divider()
                                .padding(.leading, 16)
                            
                            Button(action: {
                                manager.removeCustomCertificate()
                                BuiltInLoopbackVPNManager.shared.refreshEligibility()
                                successMessage = "已移除证书"
                            }) {
                                HStack {
                                    Spacer()
                                    Text("移除证书")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundColor(.red)
                                    Spacer()
                                }
                                .padding(.vertical, 13)
                            }
                        }
                        .background(Color(UIColor.secondarySystemGroupedBackground))
                        .cornerRadius(14)
                    }
                    
                    VStack(spacing: 0) {
                        HStack {
                            Text("证书文件")
                                .font(.system(size: 15))
                            Spacer()
                            Button(action: selectP12) {
                                Text(p12FileName.isEmpty ? "选取 .p12" : p12FileName)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(p12FileName.isEmpty ? Color(UIColor.tertiarySystemFill) : Color.accentColor.opacity(0.12))
                                    .foregroundColor(p12FileName.isEmpty ? .secondary : .accentColor)
                                    .cornerRadius(8)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        
                        Divider()
                            .padding(.leading, 16)
                        
                        HStack {
                            Text("证书密码")
                                .font(.system(size: 15))
                            Spacer()
                            SecureField("选填", text: $p12Password)
                                .multilineTextAlignment(.trailing)
                                .font(.system(size: 14, design: .monospaced))
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                        
                        Divider()
                            .padding(.leading, 16)
                        
                        HStack {
                            Text("描述文件")
                                .font(.system(size: 15))
                            Spacer()
                            Button(action: selectProvision) {
                                Text(provisionFileName.isEmpty ? "选取 .mobileprovision" : provisionFileName)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(provisionFileName.isEmpty ? Color(UIColor.tertiarySystemFill) : Color.accentColor.opacity(0.12))
                                    .foregroundColor(provisionFileName.isEmpty ? .secondary : .accentColor)
                                    .cornerRadius(8)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)

                        Divider()
                            .padding(.leading, 16)

                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showOptionalProxyProvision.toggle()
                            }
                        } label: {
                            HStack {
                                Text("VPN 扩展描述文件 (可选)")
                                    .font(.system(size: 14))
                                    .foregroundColor(.primary)
                                Spacer()
                                Text(proxyExtProvisionFileName.isEmpty ? "单描述文件可留空" : proxyExtProvisionFileName)
                                    .font(.system(size: 12))
                                    .foregroundColor(proxyExtProvisionFileName.isEmpty ? .secondary : .teal)
                                    .lineLimit(1)
                                Image(systemName: showOptionalProxyProvision ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if showOptionalProxyProvision {
                            Divider()
                                .padding(.leading, 16)

                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("扩展描述文件 (.proxy)")
                                        .font(.system(size: 14))
                                    Spacer()
                                    if !proxyExtProvisionFileName.isEmpty {
                                        Button("清除") {
                                            proxyExtProvisionData = nil
                                            proxyExtProvisionFileName = ""
                                            SigningEngine.shared.removeCustomProxyExtensionProvision()
                                        }
                                        .font(.system(size: 12))
                                        .foregroundColor(.red)
                                    }
                                    Button(action: selectProxyExtProvision) {
                                        Text(proxyExtProvisionFileName.isEmpty ? "选取扩展描述文件" : proxyExtProvisionFileName)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .lineLimit(1)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(proxyExtProvisionFileName.isEmpty ? Color(UIColor.tertiarySystemFill) : Color.teal.opacity(0.14))
                                            .foregroundColor(proxyExtProvisionFileName.isEmpty ? .secondary : .teal)
                                            .cornerRadius(8)
                                    }
                                }
                                Text("若你的单份描述文件已含「网络扩展 (packet-tunnel-provider)」权限则无需额外选择；仅当开发者账号主应用与 .proxy 扩展分别导出了两份显式描述文件时再补充。")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                        }
                    }
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(14)

                    provisionHealthSummaryCard
                    
                    // 免开系统文件弹窗：一键从「文件 App -> 我的 iPhone -> Gnoix」目录自动扫描读取证书
                    Button(action: scanSandboxCertsWithoutPicker) {
                        HStack(spacing: 8) {
                            Image(systemName: "bolt.shield.fill")
                                .font(.system(size: 14, weight: .semibold))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("⚡ 免弹窗读取：扫描 Gnoix 文件夹内证书")
                                    .font(.system(size: 13, weight: .bold))
                                Text("将 .p12 与 .mobileprovision 放入「我的 iPhone -> Gnoix」即可直接载入")
                                    .font(.system(size: 11))
                                    .opacity(0.85)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.teal.opacity(0.14))
                        .foregroundColor(.teal)
                        .cornerRadius(12)
                    }
                    
                    if let err = errorMessage {
                        Text(err)
                            .font(.system(size: 13))
                            .foregroundColor(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                    }
                    
                    if let succ = successMessage {
                        Text(succ)
                            .font(.system(size: 13))
                            .foregroundColor(.green)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                    }
                    
                    Button(action: performImport) {
                        HStack {
                            Spacer()
                            if isProcessing {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                    .scaleEffect(0.85)
                                    .padding(.trailing, 4)
                            }
                            Text(isProcessing ? "导入中..." : "导入证书")
                                .font(.system(size: 15, weight: .semibold))
                            Spacer()
                        }
                        .padding(.vertical, 13)
                        .background(canSubmit ? Color.accentColor : Color(UIColor.tertiarySystemFill))
                        .foregroundColor(canSubmit ? .white : Color(UIColor.tertiaryLabel))
                        .cornerRadius(12)
                    }
                    .disabled(!canSubmit || isProcessing)
                    .padding(.top, 4)
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("证书管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
            .onAppear {
                autoPreloadFromSandboxIfAvailable()
            }
        }
    }
    
    private var canSubmit: Bool {
        return p12Data != nil && provisionData != nil
    }
    
    /// 进入页面时静默检查 Gnoix 沙盒目录是否已有待导入的 .p12 / .mobileprovision，若有则自动预填，免去打开系统文件弹窗
    private func autoPreloadFromSandboxIfAvailable() {
        let p12Files = DocumentPickerHelper.scanSandboxFiles(matchingExtensions: ["p12", "pfx"]).filter {
            $0.lastPathComponent != "cert.p12" && $0.lastPathComponent != "ALTCertificate.p12"
        }
        let provFiles = DocumentPickerHelper.scanSandboxFiles(matchingExtensions: ["mobileprovision"])
        
        if p12Data == nil, let firstP12 = p12Files.first, let data = try? DocumentPickerHelper.readFileDataSafely(from: firstP12) {
            self.p12Data = data
            self.p12FileName = firstP12.lastPathComponent
        }
        if provisionData == nil, let firstProv = provFiles.first, let data = try? DocumentPickerHelper.readFileDataSafely(from: firstProv) {
            self.provisionData = data
            self.provisionFileName = firstProv.lastPathComponent
        }
    }
    
    private func scanSandboxCertsWithoutPicker() {
        let p12Files = DocumentPickerHelper.scanSandboxFiles(matchingExtensions: ["p12", "pfx"])
        let provFiles = DocumentPickerHelper.scanSandboxFiles(matchingExtensions: ["mobileprovision"])
        
        var loadedAny = false
        if let firstP12 = p12Files.first(where: { $0.lastPathComponent != "cert.p12" }) ?? p12Files.first,
           let data = try? DocumentPickerHelper.readFileDataSafely(from: firstP12) {
            self.p12Data = data
            self.p12FileName = firstP12.lastPathComponent
            loadedAny = true
        }
        if let firstProv = provFiles.first,
           let data = try? DocumentPickerHelper.readFileDataSafely(from: firstProv) {
            self.provisionData = data
            self.provisionFileName = firstProv.lastPathComponent
            loadedAny = true
        }
        
        if loadedAny {
            self.errorMessage = nil
            self.successMessage = "✅ 已从 Gnoix 文件夹免弹窗加载：\(p12FileName.isEmpty ? "" : p12FileName) \(provisionFileName.isEmpty ? "" : provisionFileName)"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else {
            self.errorMessage = "未在「我的 iPhone -> Gnoix」文件夹内发现 .p12 或 .mobileprovision 文件。请先在系统「文件 App」中将证书文件复制到 Gnoix 文件夹下。"
        }
    }
    
    private func selectP12() {
        DocumentPickerHelper.pickCustomCertFile(isP12: true) { data, fileName in
            self.p12Data = data
            self.p12FileName = fileName
            self.errorMessage = nil
        } onError: { err in
            self.errorMessage = err
        }
    }
    
    private func selectProvision() {
        DocumentPickerHelper.pickCustomCertFile(isP12: false) { data, fileName in
            self.provisionData = data
            self.provisionFileName = fileName
            self.errorMessage = nil
        } onError: { err in
            self.errorMessage = err
        }
    }

    private func selectProxyExtProvision() {
        DocumentPickerHelper.pickCustomCertFile(isP12: false) { data, fileName in
            self.proxyExtProvisionData = data
            self.proxyExtProvisionFileName = fileName
            self.errorMessage = nil
        } onError: { err in
            self.errorMessage = err
        }
    }

    @ViewBuilder
    private var provisionHealthSummaryCard: some View {
        let activeMainProv = provisionData ?? SigningEngine.shared.getActiveCustomSigningCredentialsData()?.provisionData
        let activeExtProv = proxyExtProvisionData ?? SigningEngine.shared.getCustomProxyExtensionProvisionData()
        if let mainData = activeMainProv,
           let mainMeta = SigningEngine.parseProvisionMetadata(from: mainData) {
            let extMeta = activeExtProv.flatMap { SigningEngine.parseProvisionMetadata(from: $0) }
            let vpnOK = mainMeta.hasVPN && (extMeta == nil || extMeta?.hasVPN == true)
            let teamOK = extMeta == nil || mainMeta.teamID.isEmpty || extMeta?.teamID.isEmpty == true || extMeta?.teamID == mainMeta.teamID
            let mainGroups = Set(SigningEngine.shared.extractApplicationGroups(from: mainData))
            let extGroups = activeExtProv.map { Set(SigningEngine.shared.extractApplicationGroups(from: $0)) } ?? mainGroups
            let sharedGroups = Array(mainGroups.intersection(extGroups))

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: vpnOK ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                        .foregroundColor(vpnOK ? .green : .orange)
                    Text("VPN 扩展签名体检")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text(extMeta == nil ? "单描述文件" : "双描述文件")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                }
                Text("• 团队: \(mainMeta.teamID.isEmpty ? "未识别" : mainMeta.teamID)\(teamOK ? "" : "（与扩展团队不一致）") · 模式: \(mainMeta.isWildcard ? "通配/全权" : mainMeta.bundleIDPattern)")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                Text(vpnOK
                     ? "• 网络扩展权限 (packet-tunnel-provider): 已包含，支持签入内置回环与网络代理"
                     : "• 网络扩展权限 (packet-tunnel-provider): 未包含，重签后 VPN 入口将提示权限缺失")
                    .font(.system(size: 11.5))
                    .foregroundColor(vpnOK ? .green : .orange)
                Text(sharedGroups.isEmpty
                     ? "• App Group: 未声明（自动使用扩展独立沙盒 + IPC 通道运行）"
                     : "• App Group: \(sharedGroups[0])")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(12)
        }
    }
    
    private func performImport() {
        guard let p12 = p12Data, let prov = provisionData else { return }
        isProcessing = true
        errorMessage = nil
        
        let trimmedPassword = p12Password.trimmingCharacters(in: .whitespacesAndNewlines)
        let extraProxyProv = proxyExtProvisionData
        
        // 移至后台线程执行 Keychain 写入与证书解析，避免主线程卡顿
        DispatchQueue.global(qos: .userInitiated).async {
            if let extraProxyProv {
                try? SigningEngine.shared.saveCustomProxyExtensionProvision(extraProxyProv)
            }
            let res = self.manager.importCustomCertificate(p12Data: p12, password: trimmedPassword, provisionData: prov)
            DispatchQueue.main.async {
                self.isProcessing = false
                if res.success {
                    BuiltInLoopbackVPNManager.shared.refreshEligibility()
                    self.successMessage = res.message
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        self.presentationMode.wrappedValue.dismiss()
                    }
                } else {
                    self.errorMessage = res.message
                }
            }
        }
    }
}
