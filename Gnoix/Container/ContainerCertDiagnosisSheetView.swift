//
//  ContainerCertDiagnosisSheetView.swift
//  Gnoix
//
//  免 JIT 证书全息对比与诊断显示面板 (可视化展现宿主与沙盒证书的比对明细与差异根因)
//

import SwiftUI
import UniformTypeIdentifiers

public struct ContainerCertDiagnosisSheetView: View {
    @ObservedObject var containerManager = GnoixContainerManager.shared
    @ObservedObject var autoSignManager = AutoSignManager.shared
    @Environment(\.presentationMode) var presentationMode
    
    @State private var showingCopiedToast: Bool = false
    @State private var isResigningHost: Bool = false
    @State private var isLightSyncingProfile: Bool = false
    @State private var showingCustomCertImport: Bool = false
    @State private var showingHostResignedAlert: Bool = false
    @State private var localAlertTitle: String = "操作提示"
    @State private var localAlertMessage: String = ""
    @State private var showingLocalAlert: Bool = false
    @State private var isHostPendingRestart: Bool = UserDefaults.standard.bool(forKey: "Gnoix_HostResignCompletedPendingRestart")
    @State private var showingNonStandardConfirmModal: Bool = false
    
    public init() {}
    
    public var body: some View {
        NavigationView {
            let diag = containerManager.diagnoseCertificate()
            ScrollView {
                VStack(spacing: 16) {
                    // MARK: - 0. 若已重签完毕等待重启生效，置顶绿色横幅引导退出
                    if isHostPendingRestart || UserDefaults.standard.bool(forKey: "Gnoix_HostResignCompletedPendingRestart") {
                        hostResignPendingRestartCard()
                    }
                    
                    // MARK: - 0.1 若存在上次闪退报错 (errno=1)，优先置顶警示
                    if let crash = diag.crashError ?? containerManager.lastContainerCrashError, !crash.isEmpty {
                        crashAlertCard(crash: crash)
                    }
                    
                    // MARK: - 1. 顶部全局状态卡片
                    statusHeaderCard(diag: diag)
                    
                    // MARK: - 2. 逐项深度对比对照表
                    comparisonTableCard(diag: diag)
                    
                    // MARK: - 3. 根因解析与原理说明
                    if !diag.isCertMatched {
                        mechanismExplanationCard(diag: diag)
                    }
                    
                    // MARK: - 4. 解决方案与操作按钮组
                    actionButtonsCard(diag: diag)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("证书全息对比诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
            .overlay(alignment: .bottom) {
                if showingCopiedToast {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text("诊断报告已复制到剪贴板")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.85))
                    .clipShape(Capsule())
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .sheet(isPresented: $showingCustomCertImport) {
                JITLessP12ImportSheetView()
            }
            .alert("🎉 宿主已成功重签并写入桌面", isPresented: $showingHostResignedAlert) {
                Button("立即退出应用 (请从桌面重新打开)", role: .destructive) {
                    exit(0)
                }
                Button("稍后手动退出", role: .cancel) {
                    presentationMode.wrappedValue.dismiss()
                }
            } message: {
                Text("全新同源证书与描述文件已覆盖安装到 iPad 桌面！\n\n⚠️ 重要原理：当前界面仍运行在重签前的旧进程 (PID: \(getpid())) 中。iOS 必须完全终结旧进程，重新从桌面点击 Gnoix 图标启动，新证书与描述文件才能真正载入内存生效！")
            }
            .alert(localAlertTitle, isPresented: $showingLocalAlert) {
                Button("好的", role: .cancel) {}
            } message: {
                Text(localAlertMessage)
            }
            .overlay {
                if showingNonStandardConfirmModal {
                    NonStandardBundleIDConfirmModal(
                        appName: "Gnoix",
                        currentBundleID: GnoixHostIdentity.currentBundleID,
                        targetBundleID: GnoixHostIdentity.canonicalBundleID ?? "cn.oily.gnoix.<TeamID>",
                        onConfirm: {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                showingNonStandardConfirmModal = false
                            }
                            executeHostResign()
                        },
                        onCancel: {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                showingNonStandardConfirmModal = false
                            }
                        }
                    )
                    .zIndex(1000)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
        }
    }

    private func executeLightweightProfileSync() {
        guard !isLightSyncingProfile, !autoSignManager.isProcessing else { return }
        isLightSyncingProfile = true
        LoopbackVPNManager.shared.refreshStatus()
        _Concurrency.Task {
            let res = await autoSignManager.lightweightSyncHostProfileForCertMatch()
            await MainActor.run {
                isLightSyncingProfile = false
                if res.success {
                    GnoixContainerManager.invalidateDiagnosisCache()
                    GnoixToastCenter.shared.showSuccess(res.message, title: "轻同步完成")
                } else {
                    localAlertTitle = "轻同步未完成"
                    localAlertMessage = res.message
                    showingLocalAlert = true
                }
            }
        }
    }

    private func executeHostResign() {
        guard !autoSignManager.isProcessing else { return }
        isResigningHost = true
        LoopbackVPNManager.shared.refreshStatus()
        let dynamicVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let hostApp = autoSignManager.sideloadedApps.first(where: { $0.isHostApp })
            ?? SideloadedApp(bundleID: Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix", appName: "Gnoix", version: dynamicVersion, isHostApp: true)
        _Concurrency.Task {
            let res = await autoSignManager.resignAndInstallApp(hostApp)
            await MainActor.run {
                isResigningHost = false
                // 拦截底层弹窗，直接在当前诊断 Sheet 最顶层弹出结果，杜绝被遮挡
                autoSignManager.showingAlert = false
                containerManager.showingAlert = false
                if res.success {
                    GnoixContainerManager.invalidateDiagnosisCache()
                    isHostPendingRestart = true
                    showingHostResignedAlert = true
                } else {
                    localAlertTitle = "重签宿主未完成"
                    localAlertMessage = res.message
                    showingLocalAlert = true
                }
            }
        }
    }
    
    // MARK: - 宿主重签完成等待重启置顶横幅
    
    private func hostResignPendingRestartCard() -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(.green)
                Text("宿主已完成重签！等待重启载入新证书")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.primary)
                Spacer()
            }
            
            Text("新签名的 Gnoix 已成功写入 iPad 主屏幕。但当前界面运行在重签前的旧实例 (PID: \(getpid()))，内存仍为旧描述文件。请点击下方按钮彻底退出，再从桌面点击 Gnoix 图标重新启动！")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .lineSpacing(2.5)
            
            Button {
                exit(0)
            } label: {
                HStack {
                    Spacer()
                    Image(systemName: "power")
                        .font(.system(size: 14, weight: .bold))
                    Text("退出应用 (重新打开生效)")
                        .font(.system(size: 13, weight: .bold))
                    Spacer()
                }
                .padding(.vertical, 10)
                .background(Color.green)
                .foregroundColor(.white)
                .cornerRadius(10)
                .shadow(color: Color.green.opacity(0.3), radius: 4, x: 0, y: 2)
            }
        }
        .padding(14)
        .background(Color.green.opacity(0.1))
        .cornerRadius(14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.green.opacity(0.35), lineWidth: 1)
        )
    }
    
    // MARK: - 闪退拦截置顶卡片
    
    private func crashAlertCard(crash: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.red)
                Text("检测到上次沙盒启动被系统拦截 (errno=1)")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.red)
                Spacer()
            }
            
            Text("核心报错日志详情：")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.secondary)
            
            Text(crash.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.primary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(UIColor.tertiarySystemGroupedBackground))
                .cornerRadius(8)
            
            HStack(spacing: 6) {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 12))
                    .foregroundColor(.orange)
                Text("根因诊断：客态应用切片签名证书不在当前宿主描述文件白名单中，iOS 内核直接强退。")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.orange)
            }
        }
        .padding(14)
        .background(Color.red.opacity(0.08))
        .cornerRadius(14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.red.opacity(0.3), lineWidth: 1)
        )
    }
    
    // MARK: - 顶部大状态卡片
    
    private func statusHeaderCard(diag: ContainerCertDiagnosis) -> some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(statusColor(diag: diag).opacity(0.15))
                    .frame(width: 58, height: 58)
                Image(systemName: statusIcon(diag: diag))
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(statusColor(diag: diag))
            }
            
            Text(statusTitle(diag: diag))
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(.primary)
                .multilineTextAlignment(.center)
            
            Text(diag.summary)
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    // MARK: - 逐项对比表格
    
    private func comparisonTableCard(diag: ContainerCertDiagnosis) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "tablecells")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.accentColor)
                Text("宿主与沙盒证书比对明细")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.primary)
                Spacer()
                Text(diag.isCertMatched ? "100% 匹配" : "指纹错配")
                    .font(.system(size: 11, weight: .bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(diag.isCertMatched ? Color.green.opacity(0.15) : Color.orange.opacity(0.15))
                    .foregroundColor(diag.isCertMatched ? .green : .orange)
                    .clipShape(Capsule())
            }
            
            Divider()
            
            // 宿主证书信息块
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(Color.blue).frame(width: 8, height: 8)
                    Text("📱 宿主 App 当前运行证书 (Host)")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.primary)
                }
                
                infoRow(label: "证书名称", value: diag.hostCertName ?? "未知 (未嵌入描述文件)")
                infoRow(label: "证书状态", value: diag.hostCertStatus, highlight: diag.hostCertStatus.contains("❌") || diag.hostCertStatus.contains("⚠️"))
                infoRow(label: "描述文件到期", value: diag.hostProfileRemainingText)
                if diag.hostCertCount > 1 {
                    infoRow(label: "授权白名单", value: "Profile 共含 \(diag.hostCertCount) 张证书 (已自动精准对齐当前沙盒私钥)")
                }
                infoRow(label: "Team ID", value: diag.hostTeamId ?? "未知")
                infoRow(label: "证书指纹 (SHA1)", value: diag.hostCertSHA1 ?? "未知", isMonospaced: true, highlight: !diag.isCertMatched)
                infoRow(label: "来源识别", value: {
                    if diag.hostCertSHA1 == nil {
                        return "未检测到描述文件 (巨魔或系统应用)"
                    } else if diag.isCertMatched {
                        return "与沙盒证书同源 (已对齐/在白名单内)"
                    } else {
                        return "外部工具签名 (SideStore/Sideloadly/Xcode等)"
                    }
                }())
            }
            .padding(12)
            .background(Color(UIColor.tertiarySystemGroupedBackground))
            .cornerRadius(10)
            
            // 沙盒免 JIT 证书信息块
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(Color.purple).frame(width: 8, height: 8)
                    Text("📦 沙盒免 JIT 证书私钥 (Sandbox P12)")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.primary)
                }
                
                infoRow(label: "证书名称", value: diag.p12CertName ?? "未配置免 JIT 证书")
                infoRow(label: "证书状态", value: diag.p12CertStatus, highlight: diag.p12CertStatus.contains("❌") || diag.p12CertStatus.contains("⚠️"))
                infoRow(label: "Team ID", value: diag.p12TeamId ?? "未配置")
                infoRow(label: "证书指纹 (SHA1)", value: diag.p12CertSHA1 ?? "未配置", isMonospaced: true, highlight: !diag.isCertMatched)
                infoRow(label: "私钥状态", value: diag.isPrivateKeyValid ? "✅ 密码正确，私钥可解密" : "❌ 私钥解密失败 (密码错误)")
            }
            .padding(12)
            .background(Color(UIColor.tertiarySystemGroupedBackground))
            .cornerRadius(10)
            
            // 比对综合结果
            VStack(spacing: 6) {
                resultItem(
                    title: "开发者账号 (Team ID)",
                    isMatch: diag.isTeamIdMatched,
                    desc: diag.isTeamIdMatched ? "完全一致 (\(diag.hostTeamId ?? ""))" : "属于不同账号 (\(diag.hostTeamId ?? "宿主") vs \(diag.p12TeamId ?? "沙盒"))"
                )
                resultItem(
                    title: "证书公私钥指纹 (SHA1)",
                    isMatch: diag.isCertMatched,
                    desc: diag.isCertMatched ? "完全一致 (100% 同源)" : "不同源 (宿主外部签名证书 vs 沙盒免 JIT 证书)"
                )
                resultItem(
                    title: "宿主描述文件白名单",
                    isMatch: diag.isCertMatched,
                    desc: diag.isCertMatched ? "沙盒证书在宿主 Profile 授权列表中" : "沙盒证书不在宿主 Profile 中 (触发 errno=1)"
                )
            }
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    // MARK: - 原理解析卡片
    
    private func mechanismExplanationCard(diag: ContainerCertDiagnosis) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "lightbulb.fill")
                    .font(.system(size: 14))
                    .foregroundColor(.yellow)
                Text("为什么会闪退 (errno=1)？")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.primary)
            }
            
            Text("""
            iOS/iPadOS 系统内核（AMFI 与 dyld）在免 JIT 环境下执行动态加载 (`dlopen`) 时有极严格的安全校验：
            
            1. 客态应用在转换为动态库并签名时，使用的是沙盒内的免 JIT 证书私钥；
            2. 宿主 Gnoix 是通过外部工具（如 SideStore、Sideloadly、Xcode 或电脑端助手）签名的；
            3. 虽然两者的 Team ID 可能相同，但公私钥指纹 (SHA1) 属于两张不同的证书；
            4. 宿主 App 运行时的 `embedded.mobileprovision` 白名单中没有沙盒这套证书，iOS 内核判定签名不同源，直接抛出 `code signature invalid (errno=1)` 强退重启。
            """)
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .lineSpacing(3)
        }
        .padding(14)
        .background(Color.yellow.opacity(0.1))
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.yellow.opacity(0.3), lineWidth: 1)
        )
    }
    
    // MARK: - 解决方案操作卡片
    
    private func actionButtonsCard(diag: ContainerCertDiagnosis) -> some View {
        VStack(spacing: 12) {
            // 实时重签进度反馈卡片（防止重签进度被当前诊断 Sheet 挡在底层）
            if isResigningHost || autoSignManager.isProcessing {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ProgressView()
                            .scaleEffect(0.85)
                            .tint(.purple)
                        Text(autoSignManager.statusMessage.isEmpty ? "正在打包并重签宿主应用..." : autoSignManager.statusMessage)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(.purple)
                            .lineLimit(2)
                        Spacer()
                        Text("\(Int(max(0.05, autoSignManager.progress) * 100))%")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(.purple)
                    }
                    ProgressView(value: max(0.05, autoSignManager.progress), total: 1.0)
                        .progressViewStyle(LinearProgressViewStyle(tint: .purple))
                }
                .padding(14)
                .background(Color.purple.opacity(0.08))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.purple.opacity(0.25), lineWidth: 1)
                )
            }
            
            let isLeafCertMismatch: Bool = {
                guard let h = diag.hostCertSHA1, !h.isEmpty,
                      let p = diag.p12CertSHA1, !p.isEmpty else { return false }
                return h.caseInsensitiveCompare(p) != .orderedSame
            }()
            let canLightSync = diag.isTeamIdMatched && !diag.isCertMatched && !isLeafCertMismatch && autoSignManager.isLoggedInApple

            // 解决方案 0：同账号免重签轻同步（首选，仅刷新宿主描述文件）
            if canLightSync {
                Button {
                    executeLightweightProfileSync()
                } label: {
                    HStack {
                        if isLightSyncingProfile {
                            ProgressView().scaleEffect(0.8).tint(.white)
                        } else {
                            Image(systemName: "bolt.shield.fill")
                                .font(.system(size: 16, weight: .bold))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(isLightSyncingProfile ? "正在轻同步描述文件..." : "轻同步宿主描述文件（免重签）")
                                .font(.system(size: 14.5, weight: .bold))
                            Text("同账号双证书共存，仅刷新描述文件，无需重装宿主")
                                .font(.system(size: 11))
                                .opacity(0.88)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(Color.green)
                    .foregroundColor(.white)
                    .cornerRadius(12)
                }
                .disabled(isLightSyncingProfile || isResigningHost || autoSignManager.isProcessing)
            }

            // 解决方案 A：一键重签宿主 (对齐 SideStore)
            Button {
                guard !autoSignManager.isProcessing else { return }
                if GnoixHostIdentity.isNonStandardIDForNewInstall && !GnoixHostIdentity.isCurrentBundleCanonicalForSavedAccount {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                        showingNonStandardConfirmModal = true
                    }
                } else {
                    executeHostResign()
                }
            } label: {
                HStack {
                    if isResigningHost || autoSignManager.isProcessing {
                        ProgressView().scaleEffect(0.8).tint(canLightSync ? .purple : .white)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.system(size: 16, weight: .bold))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isResigningHost || autoSignManager.isProcessing ? "正在重签宿主..." : "重签宿主 App")
                            .font(.system(size: 14.5, weight: .bold))
                        Text("使用同源证书重签并覆盖安装")
                            .font(.system(size: 11))
                            .opacity(0.85)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(canLightSync ? Color.purple.opacity(0.12) : Color.purple)
                .foregroundColor(canLightSync ? .purple : .white)
                .cornerRadius(12)
            }
            .disabled(isLightSyncingProfile || isResigningHost || autoSignManager.isProcessing)
            
            // 解决方案 B：导入外部签名证书 (.p12)
            Button {
                showingCustomCertImport = true
            } label: {
                HStack {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 16))
                        .foregroundColor(.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("导入外部证书 (.p12)")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.primary)
                        Text("若使用 iloader / 电脑端签名，导入同源 .p12 可免去申请新证书")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(12)
            }
            
            // 辅助操作：一键复制完整诊断报告
            Button {
                let report = buildDetailedReport(diag: diag)
                UIPasteboard.general.string = report
                withAnimation {
                    showingCopiedToast = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    withAnimation {
                        showingCopiedToast = false
                    }
                }
            } label: {
                HStack {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 13))
                    Text("复制诊断报告")
                        .font(.system(size: 13, weight: .medium))
                }
                .foregroundColor(.secondary)
                .padding(.vertical, 8)
            }
        }
    }
    
    // MARK: - 辅助子视图与方法
    
    private func infoRow(label: String, value: String, isMonospaced: Bool = false, highlight: Bool = false) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 105, alignment: .leading)
            Spacer()
            Text(value)
                .font(isMonospaced ? .system(size: 11.5, design: .monospaced) : .system(size: 12))
                .foregroundColor(highlight ? .orange : .primary)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
        }
    }
    
    private func resultItem(title: String, isMatch: Bool, desc: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isMatch ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundColor(isMatch ? .green : .red)
                .font(.system(size: 13))
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(.primary)
            Spacer()
            Text(desc)
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }
    
    private func statusColor(diag: ContainerCertDiagnosis) -> Color {
        if diag.isCertMatched { return .green }
        if !diag.isConfigured { return .gray }
        return .orange
    }
    
    private func statusIcon(diag: ContainerCertDiagnosis) -> String {
        if diag.isCertMatched { return "checkmark.shield.fill" }
        if !diag.isConfigured { return "shield.slash.fill" }
        return "exclamationmark.shield.fill"
    }
    
    private func statusTitle(diag: ContainerCertDiagnosis) -> String {
        if diag.isCertMatched { return "免 JIT 证书 100% 同源匹配" }
        if !diag.isConfigured { return "尚未配置免 JIT 证书" }
        return "证书指纹不同源 (errno=1 诱因)"
    }
    
    private func buildDetailedReport(diag: ContainerCertDiagnosis) -> String {
        return """
        【Gnoix 免 JIT 证书对比全息诊断报告】
        -------------------------------------------
        • 诊断结论: \(diag.summary)
        • 匹配状态: \(diag.isCertMatched ? "100% 匹配" : "错配 (不同源)")
        
        [📱 宿主 App 当前运行证书 (Host)]
        - 证书名称: \(diag.hostCertName ?? "未知")
        - 证书状态: \(diag.hostCertStatus)
        - 描述文件到期: \(diag.hostProfileRemainingText)
        - 授权证书数量: \(diag.hostCertCount) 张
        - Team ID: \(diag.hostTeamId ?? "未知")
        - SHA1 指纹: \(diag.hostCertSHA1 ?? "未知")
        
        [📦 沙盒免 JIT 证书私钥 (Sandbox P12)]
        - 证书名称: \(diag.p12CertName ?? "未配置")
        - 证书状态: \(diag.p12CertStatus)
        - Team ID: \(diag.p12TeamId ?? "未配置")
        - SHA1 指纹: \(diag.p12CertSHA1 ?? "未配置")
        - 私钥可用性: \(diag.isPrivateKeyValid ? "有效可解密" : "解密失败")
        
        [比对结果]
        - Team ID 一致性: \(diag.isTeamIdMatched ? "一致" : "错配")
        - SHA1 指纹一致性: \(diag.isCertMatched ? "同源" : "不同源")
        -------------------------------------------
        设备系统: iOS/iPadOS \(UIDevice.current.systemVersion)
        生成时间: \(Date())
        """
    }
}

// MARK: - 专属免 JIT 证书 (.p12) 快速导入弹窗 (适配外部签名工具/自备证书)

struct JITLessP12ImportSheetView: View {
    @ObservedObject var containerManager = GnoixContainerManager.shared
    @Environment(\.presentationMode) var presentationMode
    
    @State private var selectedP12URL: URL? = nil
    @State private var selectedFileName: String = ""
    @State private var password: String = ""
    @State private var errorMessage: String? = nil
    @State private var successMessage: String? = nil
    
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        let p12Types = [
                            UTType.pkcs12,
                            UTType(filenameExtension: "p12"),
                            UTType(filenameExtension: "pfx")
                        ].compactMap { $0 }
                        DocumentPickerHelper.pickDocument(contentTypes: p12Types, asCopy: true) { url in
                            self.selectedP12URL = url
                            self.selectedFileName = url.lastPathComponent
                            self.errorMessage = nil
                        }
                    } label: {
                        HStack {
                            Label(selectedFileName.isEmpty ? "选取 .p12 证书文件" : selectedFileName, systemImage: "doc.badge.gearshape")
                                .foregroundColor(selectedFileName.isEmpty ? .accentColor : .primary)
                            Spacer()
                            Text(selectedFileName.isEmpty ? "选取" : "更换")
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    SecureField("证书密码 (若导出时未设密码可留空)", text: $password)
                } header: {
                    Text("外部开发证书文件 (.p12)")
                } footer: {
                    Text("💡 开发者/侧载证书对齐：\n如果您通过 SideStore、Sideloadly、牛蛙助手、爱思助手或 Mac Xcode 安装 Gnoix，可尝试导入签署当前宿主时使用的 .p12 证书。\n\n导入后请重新检查证书指纹；匹配只代表证书一致，不保证所有应用都能免 JIT 启动。应用兼容性和 iOS 签名限制仍可能影响启动。")
                }
                
                if let err = errorMessage {
                    Section {
                        Text(err)
                            .font(.system(size: 13))
                            .foregroundColor(.red)
                    }
                }
                
                if let succ = successMessage {
                    Section {
                        Text(succ)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.green)
                    }
                }
                
                Section {
                    Button {
                        guard let url = selectedP12URL else { return }
                        let trimmedPass = password.trimmingCharacters(in: .whitespacesAndNewlines)
                        let res = containerManager.importP12Certificate(url: url, password: trimmedPass)
                        if res.success {
                            successMessage = res.message
                            errorMessage = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                presentationMode.wrappedValue.dismiss()
                            }
                        } else {
                            errorMessage = res.message
                            successMessage = nil
                        }
                    } label: {
                        HStack {
                            Spacer()
                            Text("立即导入生效")
                                .font(.system(size: 15, weight: .semibold))
                            Spacer()
                        }
                    }
                    .disabled(selectedP12URL == nil)
                }
            }
            .navigationTitle("导入外部免 JIT 证书 (.p12)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
    }
}
