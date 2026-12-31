//
//  ContainerBorrowShellInstallSheetView.swift
//  Gnoix
//
//  沙盒应用借壳安装至桌面 (独立原生 App · 独立系统沙盒)
//

import SwiftUI
import Foundation

public struct ContainerBorrowShellInstallSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var autoSign = AutoSignManager.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @ObservedObject private var loopbackVPN = LoopbackVPNManager.shared
    
    public let app: ContainerAppItem
    
    @State private var selectedOverrideBundleID: String = ""
    @State private var isExecuting: Bool = false
    @State private var currentStepText: String = ""
    @State private var stepProgress: Double = 0.0
    
    @State private var showingResultAlert: Bool = false
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var isSuccessResult: Bool = false
    
    @State private var isRefreshingAppIDs: Bool = false
    @State private var showingLogDetails: Bool = false
    @State private var executionResult: (success: Bool, title: String, message: String)? = nil
    
    public init(app: ContainerAppItem) {
        self.app = app
    }
    
    private var isAppleIDMode: Bool {
        return !autoSign.hasCustomCertificate
    }
    
    private var isReadyToInstall: Bool {
        if isAppleIDMode {
            guard let pf = autoSign.pairingFile, pf.hasValidCredentials else { return false }
            guard loopbackVPN.is10_7_LoopbackActive else { return false }
        }
        return !isExecuting && !autoSign.isProcessing
    }
    
    public var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    // 1. 顶部 Hero 卡片
                    headerHeroCard
                    
                    // 2. 借壳 App ID 配置卡片
                    configCard
                    
                    // 3. 通信与证书环境预检
                    preflightCard
                    
                    // 4. 正在安装时的进度展示
                    if isExecuting || autoSign.isProcessing {
                        installationProgressCard
                    }
                    
                    // 结果展示卡片
                    if let res = executionResult {
                        resultStatusCard(result: res)
                    }
                    
                    // 5. 操作按钮
                    actionButtonsCard
                    
                    // 6. 对比与技术优势说明
                    comparisonInfoCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 20)
            }
            .background(Color(UIColor.systemGroupedBackground))
            .navigationTitle("借壳安装至桌面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        dismiss()
                    }
                    .disabled(isExecuting || autoSign.isProcessing)
                }
            }
            .alert(alertTitle, isPresented: $showingResultAlert) {
                Button("确定") {
                    if isSuccessResult {
                        dismiss()
                    }
                }
            } message: {
                Text(alertMessage)
            }
            .onAppear {
                loopbackVPN.refreshStatus()
            }
        }
    }
    
    // MARK: - 1. 顶部 Hero 卡片
    private var headerHeroCard: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                if let icon = app.iconImage {
                    Image(uiImage: icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 64, height: 64)
                        .cornerRadius(14)
                        .shadow(color: Color.black.opacity(0.12), radius: 6, x: 0, y: 3)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14)
                            .fill(LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 64, height: 64)
                        Text(String(app.name.prefix(1)))
                            .font(.system(size: 28, weight: .bold))
                            .foregroundColor(.white)
                    }
                }
                
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(app.name)
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        
                        Text("独立原生")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.15))
                            .clipShape(Capsule())
                    }
                    
                    Text("BundleID: \(app.bundleId)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    
                    Text("版本 \(app.version) · 体积 \(app.sizeString)")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                }
                
                Spacer()
            }
            
            Divider().padding(.vertical, 2)
            
            Text("借壳安装直接将该沙盒应用重签并注入官方系统安装通道，在 iOS 桌面生成**真正独立的原生 App**。拥有独立的系统沙盒、全额物理运存与独立进程，彻底突破容器多任务限制。")
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
                .lineSpacing(3)
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    // MARK: - 2. 借壳 App ID 配置卡片
    private var configCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("借壳与 Bundle ID 设置")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.primary)
            
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("目标 App ID")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.primary)
                        Text("复用已有 ID 不消耗每周 10 个免费名额")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    
                    Spacer()
                    
                    Menu {
                        Button {
                            selectedOverrideBundleID = ""
                        } label: {
                            Label("自动 (使用原包 Bundle ID)", systemImage: selectedOverrideBundleID.isEmpty ? "checkmark" : "sparkles")
                        }
                        
                        let reusableList = autoSign.reusableRegisteredAppIDs
                        if !reusableList.isEmpty {
                            Divider()
                            ForEach(reusableList) { item in
                                Button {
                                    selectedOverrideBundleID = item.bundleIdentifier
                                } label: {
                                    Label("\(item.name) (\(item.bundleIdentifier))", systemImage: selectedOverrideBundleID == item.bundleIdentifier ? "checkmark" : "arrow.triangle.2.circlepath")
                                }
                            }
                        }
                        
                        if autoSign.isLoggedInApple {
                            Divider()
                            Button {
                                refreshRegisteredAppIDs()
                            } label: {
                                Label("刷新已占用 App ID 列表", systemImage: "arrow.clockwise")
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(selectedOverrideBundleID.isEmpty ? "自动 (原包)" : selectedOverrideBundleID)
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundColor(.blue)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 140, alignment: .trailing)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.blue)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.blue.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                
                // 提示语
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "lightbulb.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                    if selectedOverrideBundleID.isEmpty {
                        Text("当前选择原包 ID：若该 ID 尚未在 Apple ID 下注册，签名时将注册新 ID 并占用 1 个每周免费名额 (10 个上限)。")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    } else {
                        Text("当前已选中借壳 ID：签名器将修改应用 Bundle ID 并复用该描述文件，**完全不消耗** Apple 每周 10 个免费 App ID 名额！")
                            .font(.system(size: 11))
                            .foregroundColor(.green)
                    }
                }
                .padding(10)
                .background(Color(UIColor.tertiarySystemFill).opacity(0.5))
                .cornerRadius(8)
            }
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    // MARK: - 3. 通信与证书环境预检
    private var preflightCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("环境与通道预检")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.primary)
            
            VStack(spacing: 8) {
                // 证书模式
                statusRow(
                    title: "签名凭据",
                    value: autoSign.hasCustomCertificate ? "独立 P12 个人/企业证书 (免 VPN)" : (autoSign.isLoggedInApple ? "Apple ID 开发者自签" : "未登录 Apple ID"),
                    isOk: autoSign.hasCustomCertificate || autoSign.isLoggedInApple
                )
                
                if isAppleIDMode {
                    Divider().padding(.leading, 8)
                    
                    // 配对文件
                    let hasPairing = (autoSign.pairingFile?.hasValidCredentials == true)
                    statusRow(
                        title: "设备配对凭证",
                        value: hasPairing ? "已配置 (UDID: \(autoSign.pairingFile?.udid.prefix(8) ?? "")...)" : "缺少配对文件 (请在自签中心导入)",
                        isOk: hasPairing
                    )
                    
                    Divider().padding(.leading, 8)
                    
                    // 回环 VPN
                    let vpnActive = loopbackVPN.is10_7_LoopbackActive
                    statusRow(
                        title: "本机通道",
                        value: vpnActive ? "已就绪" : "未就绪（连 Wi-Fi/开热点，或开回环 VPN）",
                        isOk: vpnActive
                    )
                }
            }
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    private func statusRow(title: String, value: String, isOk: Bool) -> some View {
        HStack {
            Image(systemName: isOk ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(isOk ? .green : .orange)
                .font(.system(size: 13))
            Text(title)
                .font(.system(size: 13))
                .foregroundColor(.primary)
            Spacer()
            Text(value)
                .font(.system(size: 12))
                .foregroundColor(isOk ? .secondary : .orange)
                .lineLimit(1)
        }
    }
    
    // MARK: - 4. 正在安装时的进度展示
    private var installationProgressCard: some View {
        VStack(spacing: 12) {
            HStack {
                ProgressView()
                    .scaleEffect(0.9)
                Text(currentStepText.isEmpty ? autoSign.statusMessage : currentStepText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                Spacer()
            }
            
            ProgressView(value: autoSign.isProcessing ? autoSign.progress : stepProgress, total: 1.0)
                .progressViewStyle(LinearProgressViewStyle(tint: .blue))
            
            if !autoSign.signingLogs.isEmpty {
                DisclosureGroup("查看实时签名与安装日志 (\(autoSign.signingLogs.count) 条)", isExpanded: $showingLogDetails) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(autoSign.signingLogs.suffix(30), id: \.self) { line in
                                Text(line)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .frame(maxHeight: 120)
                }
                .font(.system(size: 12))
            }
        }
        .padding(14)
        .background(Color.blue.opacity(0.06))
        .cornerRadius(14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.blue.opacity(0.18), lineWidth: 0.8)
        )
    }
    
    // MARK: - 5. 操作按钮卡片
    private var actionButtonsCard: some View {
        VStack(spacing: 10) {
            Button {
                startBorrowShellInstallation()
            } label: {
                HStack(spacing: 8) {
                    if isExecuting || autoSign.isProcessing {
                        ProgressView().tint(.white)
                        Text("正在打包并借壳安装中...")
                            .font(.system(size: 15, weight: .semibold))
                    } else {
                        Image(systemName: "arrow.down.app.fill")
                            .font(.system(size: 15, weight: .semibold))
                        Text("一键借壳安装至主屏幕")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(isReadyToInstall ? Color.blue : Color.gray.opacity(0.5))
                .cornerRadius(12)
            }
            .disabled(!isReadyToInstall)
            
            if !isReadyToInstall && !isExecuting && !autoSign.isProcessing {
                Text("⚠️ 免费 Apple ID 模式需导入配对文件，并连接 Wi-Fi/开热点或开启回环 VPN。")
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
                    .multilineTextAlignment(.center)
            }
        }
    }
    
    // MARK: - 6. 对比与技术优势说明
    private var comparisonInfoCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.blue)
                Text("容器模式 VS 借壳安装对比")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.primary)
            }
            
            VStack(spacing: 6) {
                comparisonRow(feature: "可用运行内存", container: "受限 (约 150MB~450MB)", shell: "全额物理大运存 (4GB~8GB)")
                comparisonRow(feature: "系统沙盒环境", container: "容器共享沙盒空间", shell: "iOS 官方完全隔离独立沙盒")
                comparisonRow(feature: "桌面启动表现", container: "WebClip 网页书签跳转", shell: "SpringBoard 真实原生独立 App")
                comparisonRow(feature: "后台常驻与通知", container: "依赖主应用前台拉起", shell: "原生后台刷新与通知支持")
                comparisonRow(feature: "App ID 名额消耗", container: "免签不消耗名额", shell: "复用已占用 ID 免消耗")
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    private func comparisonRow(feature: String, container: String, shell: String) -> some View {
        HStack(alignment: .top) {
            Text(feature)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(.primary)
                .frame(width: 90, alignment: .leading)
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text(shell)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.blue)
                Text("容器: \(container)")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 3)
    }
    
    // MARK: - 结果展示卡片
    @ViewBuilder
    private func resultStatusCard(result: (success: Bool, title: String, message: String)) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: result.success ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundColor(result.success ? .green : .red)
                    .font(.system(size: 20))
                Text(result.title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.primary)
            }
            Text(result.message)
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .lineSpacing(3)
            
            if result.success {
                Button {
                    dismiss()
                } label: {
                    Text("完成并返回")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background(Color.green)
                        .cornerRadius(10)
                }
                .padding(.top, 4)
            }
        }
        .padding(16)
        .background(result.success ? Color.green.opacity(0.08) : Color.red.opacity(0.08))
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(result.success ? Color.green.opacity(0.25) : Color.red.opacity(0.25), lineWidth: 1)
        )
    }
    
    // MARK: - 执行借壳安装
    private func startBorrowShellInstallation() {
        guard !isExecuting else { return }
        executionResult = nil
        isExecuting = true
        stepProgress = 0.05
        currentStepText = "正在将沙盒《\(app.name)》打包为标准安装包..."
        
        Task {
            var exportedIPAURL: URL? = nil
            do {
                // 1. 打包沙盒 App 为标准 Payload IPA
                stepProgress = 0.15
                let ipaURL = try await containerManager.exportAppAsIPA(app: app)
                exportedIPAURL = ipaURL
                
                // 2. 调用自动签名直装引擎
                currentStepText = "沙盒打包完成，正在启动同源签名并注入安装..."
                stepProgress = 0.25
                
                let targetOverride = selectedOverrideBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                let overrideID = targetOverride.isEmpty ? nil : targetOverride
                
                let result = await autoSign.installExternalIPA(url: ipaURL, targetBundleIDOverride: overrideID)
                
                // 3. 清理临时 IPA
                if let tempURL = exportedIPAURL {
                    try? FileManager.default.removeItem(at: tempURL)
                }
                
                await MainActor.run {
                    self.isExecuting = false
                    self.isSuccessResult = result.success
                    if result.success {
                        let msg = "《\(app.name)》已成功借壳安装至您的 iOS 主屏幕！现在返回手机桌面即可像原生应用一样直接使用，享有独立沙盒与完整设备运存。"
                        self.executionResult = (true, "借壳安装成功", msg)
                        GnoixToastCenter.shared.showSuccess(msg, title: "🎉 借壳安装成功")
                        self.dismiss()
                    } else {
                        let title = "安装未完成"
                        let msg = result.message
                        self.alertTitle = title
                        self.alertMessage = msg
                        self.executionResult = (false, title, msg)
                    }
                }
            } catch {
                if let tempURL = exportedIPAURL {
                    try? FileManager.default.removeItem(at: tempURL)
                }
                await MainActor.run {
                    self.isExecuting = false
                    self.isSuccessResult = false
                    let title = "打包或安装失败"
                    let msg = error.localizedDescription
                    self.alertTitle = title
                    self.alertMessage = msg
                    self.executionResult = (false, title, msg)
                }
            }
        }
    }
    
    private func refreshRegisteredAppIDs() {
        guard !isRefreshingAppIDs else { return }
        isRefreshingAppIDs = true
        Task {
            _ = await autoSign.fetchAccountAppIDs(force: true)
            await MainActor.run {
                self.isRefreshingAppIDs = false
            }
        }
    }
}
