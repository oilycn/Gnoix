import SwiftUI
import GnoixPluginKit

/// 10 槽位 App ID 周配额可视化指示条（颜色 + 高度区分已占用与可用空位）
struct AppIDQuotaSlotBar: View {
    let liveCount: Int
    let coolingCount: Int
    let unknownCount: Int
    let maxQuota: Int
    var barHeight: CGFloat = 5
    var spacing: CGFloat = 4

    private enum SlotKind {
        case live, cooling, unknown, available
    }

    private var slots: [SlotKind] {
        let total = max(1, maxQuota)
        var result: [SlotKind] = []
        result.append(contentsOf: repeatElement(.live, count: min(max(0, liveCount), total)))
        if result.count < total {
            result.append(contentsOf: repeatElement(.cooling, count: min(max(0, coolingCount), total - result.count)))
        }
        if result.count < total {
            result.append(contentsOf: repeatElement(.unknown, count: min(max(0, unknownCount), total - result.count)))
        }
        while result.count < total {
            result.append(.available)
        }
        return result
    }

    var body: some View {
        HStack(alignment: .center, spacing: spacing) {
            ForEach(Array(slots.enumerated()), id: \.offset) { _, kind in
                slotView(for: kind)
            }
        }
    }

    @ViewBuilder
    private func slotView(for kind: SlotKind) -> some View {
        if kind == .available {
            Capsule(style: .continuous)
                .fill(Color.green)
                .frame(height: barHeight + max(2.5, barHeight * 0.65))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.green.opacity(0.28), lineWidth: 1)
                )
        } else {
            Capsule(style: .continuous)
                .fill(color(for: kind))
                .frame(height: barHeight)
        }
    }

    private func color(for kind: SlotKind) -> Color {
        switch kind {
        case .live:
            return Color.blue.opacity(0.85)
        case .cooling:
            return Color.orange
        case .unknown:
            return Color.secondary.opacity(0.4)
        case .available:
            return Color.green
        }
    }
}

/// 现代化模块化自签与容器设置控制面板 (卡片式 + 胶囊状态仪表盘 + 极客选项折叠减负)
struct AutoSignSettingsSheetView: View {
    @ObservedObject var manager = AutoSignManager.shared
    @Binding var activeSheet: AutoSignActiveSheet?
    @Binding var activeModal: CustomModalType?
    @Environment(\.presentationMode) var presentationMode
    
    /// 低频与极客功能默认收起，保持主界面清爽
    @State private var showAdvancedGeekOptions: Bool = false
    /// 高危操作的二次确认
    @State private var showingLogoutConfirm: Bool = false
    @State private var showingRemoveP12Confirm: Bool = false
    /// 签名 Team 改选：拉取到的 Team 列表 / 选择器呈现 / 拉取中 / 拉取失败提示
    @State private var teamPickerTeams: [ALTTeam] = []
    @State private var showingTeamPickerSheet: Bool = false
    @State private var isLoadingTeamChoices: Bool = false
    @State private var teamFetchErrorMessage: String? = nil
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // 1. 顶部状态胶囊控制台
                    heroDashboardCard
                    
                    // 2. 新手引导横幅 + 核心双卡 (签名账号/证书 + 设备配对凭证)
                    quickActionGrid
                    
                    // 3. 常用功能列表 (切换 P12 / 服务体检 / Siri 自动续签)
                    commonToolsCard
                    
                    // 3.5 快捷指令安全密钥 (URL Scheme 续签鉴权)
                    shortcutsSecretCard
                    
                    // 4. 底部折叠面板：高级与极客选项 (Anisette 引擎 / 外部容器同步 / 导出 P12 / OTA 设置)
                    advancedGeekCollapsibleSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("自签与容器设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
            .confirmationDialog(
                "退出 Apple ID？",
                isPresented: $showingLogoutConfirm,
                titleVisibility: .visible
            ) {
                Button("退出登录", role: .destructive) {
                    presentationMode.wrappedValue.dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        manager.logoutAppleID()
                    }
                }
                Button("取消", role: .cancel) { }
            } message: {
                Text("将清除本机保存的账号密码与登录会话；已安装的应用与证书不受影响，但自动续签会停止。")
            }
            .confirmationDialog(
                "移除当前 P12 证书？",
                isPresented: $showingRemoveP12Confirm,
                titleVisibility: .visible
            ) {
                Button("移除证书", role: .destructive) {
                    presentationMode.wrappedValue.dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        manager.removeCustomCertificate()
                    }
                }
                Button("取消", role: .cancel) { }
            } message: {
                Text("将删除本机保存的 P12 与描述文件，并切回 Apple ID 免费自签模式。若本机是唯一副本，删除后无法恢复。")
            }
            .sheet(isPresented: $showingTeamPickerSheet) {
                TeamPickerSheetView(
                    teams: teamPickerTeams,
                    selectedTeamID: manager.rememberedTeamIDForCurrentAccount,
                    onSelect: { team in
                        manager.rememberTeamSelection(team)
                        showingTeamPickerSheet = false
                    },
                    onCancel: {
                        showingTeamPickerSheet = false
                    }
                )
            }
        }
    }
    
    // MARK: - 1. 顶部状态胶囊控制台 (Dashboard Hero)
    
    @ViewBuilder
    private var heroDashboardCard: some View {
        VStack(spacing: 12) {
            // 顶排状态与证书标识
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(manager.hasCustomCertificate ? Color.orange.opacity(0.15) : Color.blue.opacity(0.15))
                        .frame(width: 38, height: 38)
                    Image(systemName: manager.hasCustomCertificate ? "key.fill" : "apple.logo")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(manager.hasCustomCertificate ? .orange : .blue)
                }
                
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(manager.hasCustomCertificate ? "Ad-Hoc 专属证书" : (manager.isLoggedInApple ? "Apple 开发者账号" : "免费 Apple ID 签"))
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.primary)
                        
                        Circle()
                            .fill(Color.green)
                            .frame(width: 6, height: 6)
                    }
                    
                    Text(manager.hasCustomCertificate ? (manager.certInfo.teamName ?? "独立分发证书") : (manager.isLoggedInApple && !manager.config.appleID.isEmpty ? manager.config.appleID : "支持任意个人账号 · 7天自动续签"))
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    
                    if !manager.hasCustomCertificate && manager.isLoggedInApple && !manager.config.appleID.isEmpty {
                        let health = SigningBackendRegistry.shared.current.backendSessionHealth(appleID: manager.config.appleID)
                        HStack(spacing: 4) {
                            Image(systemName: health.isHealthy ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                                .font(.system(size: 9.5))
                                .foregroundColor(health.isHealthy ? .green : .orange)
                            Text(health.label)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(health.isHealthy ? .secondary : .orange)
                                .lineLimit(1)
                            if health.hasSharedPrivateKey {
                                Text("· 私钥已同步")
                                    .font(.system(size: 10))
                                    .foregroundColor(.blue.opacity(0.85))
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                
                Spacer()
                
                // 剩余天数大胶囊
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 4) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11))
                        Text("\(max(0, manager.certInfo.daysRemaining)) 天")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .foregroundColor(manager.certInfo.daysRemaining > 3 ? .green : .orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background((manager.certInfo.daysRemaining > 3 ? Color.green : Color.orange).opacity(0.12))
                    .clipShape(Capsule())
                    
                    Text("证书有效期")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
            
            // 签名 Team 行（仅 Apple ID 模式且已登录时显示；自定义证书模式不走 Team 选择）
            if !manager.hasCustomCertificate && manager.isLoggedInApple && !manager.config.appleID.isEmpty {
                Divider()
                
                Button {
                    loadTeamChoicesForSettings()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "person.2.circle.fill")
                            .font(.system(size: 16))
                            .foregroundColor(.blue)
                        
                        VStack(alignment: .leading, spacing: 2) {
                            Text("签名 Team")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.primary)
                            if let rememberedID = manager.rememberedTeamIDForCurrentAccount {
                                let displayName: String = {
                                    if manager.certInfo.teamID == rememberedID, let name = manager.certInfo.teamName, !name.isEmpty {
                                        return "\(name)（\(rememberedID)）"
                                    }
                                    return rememberedID
                                }()
                                Text("已选：\(displayName)")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            } else {
                                Text("自动（上次使用或列表首个）")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(.orange)
                                    .lineLimit(1)
                            }
                        }
                        
                        Spacer()
                        
                        if isLoadingTeamChoices {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("改选")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(.blue)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.secondary.opacity(0.6))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(isLoadingTeamChoices)
                
                if let teamError = teamFetchErrorMessage {
                    Text(teamError)
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            
            // 底排指标胶囊列 (仅在 Apple ID 登录时显示配额与快捷操作)
            if manager.isLoggedInApple && !manager.config.appleID.isEmpty {
                Divider()
                
                HStack(spacing: 8) {
                    // 周配额胶囊
                    Button {
                        presentationMode.wrappedValue.dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            activeSheet = .registeredAppIDs
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "number.square.fill")
                                .font(.system(size: 12))
                                .foregroundColor(.purple)
                            Text("周配额: \(manager.registeredAppIDs.count)/10 个")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(.primary)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9))
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(Color(UIColor.tertiarySystemGroupedBackground))
                        .clipShape(Capsule())
                    }
                    
                    // 云端证书清单
                    Button {
                        presentationMode.wrappedValue.dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            activeSheet = .cloudCertificates
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "signature")
                                .font(.system(size: 11))
                                .foregroundColor(.blue)
                            Text("云端证书")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(.primary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4.5)
                        .background(Color(UIColor.tertiarySystemGroupedBackground))
                        .clipShape(Capsule())
                    }
                    
                    Spacer()
                    
                    // 退出 Apple ID
                    Button(role: .destructive) {
                        showingLogoutConfirm = true
                    } label: {
                        Text("退出")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.red)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.red.opacity(0.1))
                            .clipShape(Capsule())
                    }
                }
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.05), lineWidth: 0.5)
        )
    }
    
    // MARK: - 2. 新手配置向导 + 核心双卡网格 (精简减负版)
    
    @ViewBuilder
    private var quickActionGrid: some View {
        VStack(spacing: 12) {
            // 新手配置向导引导条
            Button {
                presentationMode.wrappedValue.dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    activeSheet = .setupWizard
                }
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        LinearGradient(colors: [Color.blue, Color.purple], startPoint: .topLeading, endPoint: .bottomTrailing)
                            .frame(width: 36, height: 36)
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundColor(.white)
                    }
                    
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("新手配置向导")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(.primary)
                            Text("新手必看")
                                .font(.system(size: 9.5, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.purple.opacity(0.15))
                                .foregroundColor(.purple)
                                .clipShape(Capsule())
                        }
                        Text("Apple ID 与配对 4 步快速上手")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                    }
                    
                    Spacer()
                    
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary.opacity(0.6))
                }
                .padding(12)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.purple.opacity(0.25), lineWidth: 0.8)
                )
            }
            .buttonStyle(PlainButtonStyle())
            
            // 核心双卡：左卡「账号或 Anisette 服务器」 + 右卡「设备配对凭证」
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                // 卡片 1: 已登录 Apple ID 时直接作为 Anisette 服务器快捷入口（顶部仪表盘已有周配额入口，避免重复）
                if manager.hasCustomCertificate {
                    gridCard(
                        icon: "key.fill",
                        iconColor: .orange,
                        title: "独立 P12 证书",
                        subtitle: "已导入 Ad-Hoc 证书",
                        badge: "管理",
                        badgeColor: .orange
                    ) {
                        presentationMode.wrappedValue.dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            activeSheet = .importCustomCert
                        }
                    }
                } else if manager.isLoggedInApple {
                    gridCard(
                        icon: "cpu.fill",
                        iconColor: .blue,
                        title: "Anisette 引擎",
                        subtitle: "节点: \(URL(string: manager.config.anisetteServerURL)?.host ?? "未配置")",
                        badge: "远程模式",
                        badgeColor: .blue
                    ) {
                        presentationMode.wrappedValue.dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            activeSheet = .editAnisette
                        }
                    }
                } else {
                    gridCard(
                        icon: "person.badge.key.fill",
                        iconColor: .blue,
                        title: "登录 Apple ID",
                        subtitle: "7天免费续签·免JIT",
                        badge: "推荐",
                        badgeColor: .blue
                    ) {
                        presentationMode.wrappedValue.dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            activeSheet = .appleLogin
                        }
                    }
                }
                
                // 卡片 2: 设备配对凭证 (统一打开设备配对与 UDID 管理面板，支持系统文件选择 + 免弹窗沙盒目录/剪贴板直读)
                gridCard(
                    icon: "link.circle.fill",
                    iconColor: .teal,
                    title: "设备配对凭证",
                    subtitle: "直装与应用后台同步",
                    badge: manager.pairingFile != nil ? "已配对" : "未配对",
                    badgeColor: manager.pairingFile != nil ? .teal : .orange
                ) {
                    presentationMode.wrappedValue.dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        activeSheet = .editUDID
                    }
                }
            }
        }
    }
    
    @ViewBuilder
    private func gridCard(
        icon: String,
        iconColor: Color,
        title: String,
        subtitle: String,
        badge: String,
        badgeColor: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(iconColor.opacity(0.14))
                            .frame(width: 32, height: 32)
                        Image(systemName: icon)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(iconColor)
                    }
                    
                    Spacer()
                    
                    Text(badge)
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(badgeColor)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.12))
                        .clipShape(Capsule())
                }
                
                VStack(alignment: .leading, spacing: 2.5) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(14)
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.primary.opacity(0.05), lineWidth: 0.5)
            )
        }
        .buttonStyle(PlainButtonStyle())
    }
    
    // MARK: - 3. 常用功能与自动化
    
    @ViewBuilder
    private var commonToolsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("常用功能")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.leading, 4)
            
            VStack(spacing: 0) {
                // 导入外部 P12 证书入口 (若未导入)
                if !manager.hasCustomCertificate {
                    Button {
                        presentationMode.wrappedValue.dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            activeSheet = .importCustomCert
                        }
                    } label: {
                        settingsRow(
                            icon: "doc.badge.plus",
                            iconColor: .teal,
                            title: "导入独立 P12 证书",
                            subtitle: "导入第三方个人/企业一年有效证书"
                        ) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    Divider().padding(.leading, 52)
                } else {
                    // 若已导入 P12，提供移除当前证书选项
                    Button(role: .destructive) {
                        showingRemoveP12Confirm = true
                    } label: {
                        settingsRow(
                            icon: "trash.fill",
                            iconColor: .red,
                            title: "移除当前 P12 证书",
                            subtitle: "恢复为 Apple ID 免费自签模式"
                        ) {
                            Text("移除")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundColor(.red)
                        }
                    }
                    
                    Divider().padding(.leading, 52)
                }
                
                if !manager.isLoggedInApple || manager.hasCustomCertificate {
                    // 未登录 Apple ID 或处于独立 P12 模式时，在常用列表中保留 Anisette 服务器入口
                    Button {
                        presentationMode.wrappedValue.dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            activeSheet = .editAnisette
                        }
                    } label: {
                        settingsRow(
                            icon: "cpu.fill",
                            iconColor: .blue,
                            title: "Anisette 服务器",
                            subtitle: "节点: \(URL(string: manager.config.anisetteServerURL)?.host ?? "未配置")"
                        ) {
                            HStack(spacing: 6) {
                                Text("远程")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundColor(.blue)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.blue.opacity(0.12))
                                    .cornerRadius(5)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    
                    Divider().padding(.leading, 52)
                }
                
                // 服务链路体检
                Button {
                    presentationMode.wrappedValue.dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        activeSheet = .healthCheck
                    }
                } label: {
                    settingsRow(
                        icon: "heart.text.square.fill",
                        iconColor: .green,
                        title: "服务链路体检",
                        subtitle: "自检证书健康度、本地网络与守护进程状态"
                    ) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.secondary)
                    }
                }
                
                Divider().padding(.leading, 52)
                
                // Siri 自动续签指令
                Button {
                    presentationMode.wrappedValue.dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        activeSheet = .shortcutsHelp
                    }
                } label: {
                    settingsRow(
                        icon: "sparkles.rectangle.stack.fill",
                        iconColor: .pink,
                        title: "快捷指令自动续签",
                        subtitle: "到期前每日后台静默续签，防过期掉签"
                    ) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.secondary)
                    }
                }
                
                Divider().padding(.leading, 52)
                
                // AI 插件调试 (MCP 协议)
                NavigationLink {
                    GnoixMCPControlView()
                } label: {
                    settingsRow(
                        icon: "cpu.fill",
                        iconColor: .teal,
                        title: "AI 插件调试 (MCP)",
                        subtitle: GnoixMCPServer.shared.isRunning ? "监听中 · 允许 AI 编码助手远程排查沙盒" : "支持 Claude Desktop / Cursor 远程调试协议"
                    ) {
                        HStack(spacing: 6) {
                            Text(GnoixMCPServer.shared.isRunning ? "监听中" : "未启动")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(GnoixMCPServer.shared.isRunning ? .green : .secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background((GnoixMCPServer.shared.isRunning ? Color.green : Color.secondary).opacity(0.12))
                                .cornerRadius(5)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(14)
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.primary.opacity(0.05), lineWidth: 0.5)
            )
        }
    }
    
    // MARK: - 3.5 快捷指令安全密钥 (URL Scheme 续签鉴权)
    
    @ViewBuilder
    private var shortcutsSecretCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            settingsRow(
                icon: "key.fill",
                iconColor: .orange,
                title: "快捷指令安全密钥",
                subtitle: "防止其他 App 通过 URL 未授权触发续签"
            ) {
                Text(manager.config.shortcutsSecretKey.isEmpty ? "未启用" : "已启用")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(manager.config.shortcutsSecretKey.isEmpty ? .secondary : .green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((manager.config.shortcutsSecretKey.isEmpty ? Color.secondary : Color.green).opacity(0.12))
                    .cornerRadius(5)
            }
            
            VStack(alignment: .leading, spacing: 8) {
                if manager.config.shortcutsSecretKey.isEmpty {
                    Text("未启用：任何 App 都可通过 gnoix://autosign/renew 触发续签。生成密钥后，URL 续签必须带上 secret 参数；系统快捷指令（AppIntent）不受影响。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    
                    Button {
                        manager.config.shortcutsSecretKey = makeShortcutsSecret()
                        manager.saveConfig()
                    } label: {
                        Text("生成随机密钥并启用")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.blue)
                    }
                    .buttonStyle(PlainButtonStyle())
                } else {
                    Text(manager.config.shortcutsSecretKey)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundColor(.primary)
                        .textSelection(.enabled)
                    
                    Text("已启用：通过 URL（gnoix://autosign/renew）触发续签时，链接必须带上 ?secret= 参数（续签指引页的备用链接会自动带上）；系统快捷指令（AppIntent）不受影响。请勿将密钥或带密钥的链接外传。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    
                    HStack(spacing: 16) {
                        Button {
                            UIPasteboard.general.string = manager.config.shortcutsSecretKey
                        } label: {
                            Text("复制密钥")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.blue)
                        }
                        .buttonStyle(PlainButtonStyle())
                        
                        Button {
                            manager.config.shortcutsSecretKey = makeShortcutsSecret()
                            manager.saveConfig()
                        } label: {
                            Text("重新生成")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.blue)
                        }
                        .buttonStyle(PlainButtonStyle())
                        
                        Button {
                            manager.config.shortcutsSecretKey = ""
                            manager.saveConfig()
                        } label: {
                            Text("停用")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.red)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.primary.opacity(0.05), lineWidth: 0.5)
        )
    }
    
    /// 拉取 Team 列表供设置页改选（只取列表；选定后经 Manager 的 rememberTeamSelection 统一写入记忆）
    private func loadTeamChoicesForSettings() {
        guard !isLoadingTeamChoices else { return }
        isLoadingTeamChoices = true
        teamFetchErrorMessage = nil
        AppleAuthService.shared.fetchAvailableTeams { result in
            DispatchQueue.main.async {
                isLoadingTeamChoices = false
                switch result {
                case .success(let teams):
                    if teams.isEmpty {
                        teamFetchErrorMessage = "未获取到可用的开发者 Team，请确认账号状态后重试。"
                    } else {
                        teamPickerTeams = teams
                        showingTeamPickerSheet = true
                    }
                case .failure(let error):
                    teamFetchErrorMessage = "获取 Team 列表失败：\(error.localizedDescription)"
                }
            }
        }
    }
    
    /// 生成 32 位随机十六进制密钥 (基于 UUID 随机源，无需额外依赖)
    private func makeShortcutsSecret() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
    
    // MARK: - 4. 高级选项 (默认折叠收口，减轻视觉负担)
    
    @ViewBuilder
    private var advancedGeekCollapsibleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                    showAdvancedGeekOptions.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(.secondary)
                    Text("高级选项")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.secondary)
                    Spacer()
                    Image(systemName: showAdvancedGeekOptions ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.primary.opacity(0.05), lineWidth: 0.5)
                )
            }
            .buttonStyle(PlainButtonStyle())
            
            if showAdvancedGeekOptions {
                VStack(spacing: 0) {
                    // 0. 默认自签注入 App Group 应用组开关
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.green)
                            Image(systemName: "square.stack.3d.up.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(.white)
                        }
                        .frame(width: 28, height: 28)
                        
                        Toggle(isOn: Binding(
                            get: { manager.config.enableAppGroupsOnSign },
                            set: { newValue in
                                manager.config.enableAppGroupsOnSign = newValue
                                manager.saveConfig()
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("自签注入 App Group 权限")
                                    .font(.system(size: 14.5))
                                    .foregroundColor(.primary)
                                Text("兼容 GestaltX / WQFiles 等需要应用组的应用")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .tint(.blue)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    
                    Divider().padding(.leading, 52)
                    
                    // 1. 导出容器 P12 证书
                    Button {
                        presentationMode.wrappedValue.dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            activeSheet = .exportP12
                        }
                    } label: {
                        settingsRow(
                            icon: "arrow.up.doc.fill",
                            iconColor: .purple,
                            title: "导出容器 P12 证书",
                            subtitle: "自定义密码安全导出 .p12 证书文件"
                        ) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    Divider().padding(.leading, 52)
                    
                    // 3. 手动同步至容器免 JIT (含独立 LiveContainer 联动)
                    Button {
                        presentationMode.wrappedValue.dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            manager.syncCertificateToLiveContainer()
                        }
                    } label: {
                        settingsRow(
                            icon: "shippingbox.fill",
                            iconColor: .indigo,
                            title: "同步证书至容器",
                            subtitle: "注入内置容器或外部 LiveContainer"
                        ) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    // 4. 无线直装设置 (Ad-Hoc OTA)
                    if manager.hasCustomCertificate {
                        Divider().padding(.leading, 52)
                        
                        Button {
                            presentationMode.wrappedValue.dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                activeSheet = .otaSettings
                            }
                        } label: {
                            settingsRow(
                                icon: "antenna.radiowaves.left.and.right",
                                iconColor: .cyan,
                                title: "无线直装设置 (Ad-Hoc OTA)",
                                subtitle: "配置局域网直装清单与公信分发通道"
                            ) {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(14)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.primary.opacity(0.05), lineWidth: 0.5)
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
    
    // MARK: - 辅助组件：系统级高质感设置行
    
    @ViewBuilder
    private func settingsRow<Trailing: View>(
        icon: String,
        iconColor: Color,
        title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(iconColor)
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white)
            }
            .frame(width: 28, height: 28)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14.5))
                    .foregroundColor(.primary)
                if let sub = subtitle, !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            
            Spacer()
            
            trailing()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

/// 独立 Apple ID 登录弹窗 (Sheet)
struct AppleLoginSheetView: View {
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject var manager = AutoSignManager.shared
    @State private var inputAppleID: String = ""
    @State private var inputPassword: String = ""
    @State private var showingAnisetteConfigModal: Bool = false
    @FocusState private var is2FAFocused: Bool
    
    var body: some View {
        NavigationStack {
            ScrollView {
                if manager.showingTwoFactorInput {
                    twoFactorContentView
                } else {
                    loginCredentialsContentView
                }
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle(LocalizedStringKey(manager.showingTwoFactorInput ? "双重认证" : "登录 Apple ID"))
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showingAnisetteConfigModal) {
                EditServerURLCard(
                    initialURL: manager.config.anisetteServerURL,
                    initialClientInfo: manager.config.clientInfo,
                    initialUserAgent: manager.config.userAgent,
                    initialMode: manager.config.anisetteMode,
                    onSave: { newURL, newClientInfo, newUserAgent, newMode, _ in
                        manager.config.anisetteServerURL = newURL
                        manager.config.clientInfo = newClientInfo
                        manager.config.userAgent = newUserAgent
                        manager.config.anisetteMode = newMode
                        manager.saveConfig()
                        showingAnisetteConfigModal = false
                    },
                    onDismiss: {
                        showingAnisetteConfigModal = false
                    }
                )
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") {
                        if manager.showingTwoFactorInput {
                            manager.cancelTwoFactor()
                        } else {
                            presentationMode.wrappedValue.dismiss()
                        }
                    }
                    .disabled(manager.isLoggingInApple || manager.isProcessing)
                }
                
                if manager.showingTwoFactorInput {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        if manager.isProcessing {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Button("确定") {
                                manager.submitTwoFactorCode()
                            }
                            .font(.system(size: 15, weight: .semibold))
                            .disabled(manager.twoFactorCode.count < 6)
                        }
                    }
                }
            }
            .onChange(of: manager.showingTwoFactorInput) { show in
                if show {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        is2FAFocused = true
                    }
                }
            }
            .onChange(of: manager.isLoggedInApple) { loggedIn in
                if loggedIn {
                    presentationMode.wrappedValue.dismiss()
                }
            }
            .onChange(of: manager.showingAlert) { show in
                // 收到提示弹窗且不是在等待 2FA 输入时，自动关闭登录窗口以展示返回弹窗
                if show && !manager.showingTwoFactorInput {
                    presentationMode.wrappedValue.dismiss()
                }
            }
            .onAppear {
                if !manager.config.appleID.isEmpty {
                    inputAppleID = manager.config.appleID
                }
                if let savedPwd = SecureStore.value(for: "gnoix_apple_password") ?? SecureStore.value(for: "wftv_apple_password") ?? (manager.applePassword.isEmpty ? nil : manager.applePassword) {
                    inputPassword = savedPwd
                }
            }
        }
    }
    
    @ViewBuilder
    private var twoFactorContentView: some View {
        VStack(spacing: 22) {
            Spacer().frame(height: 10)
            
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 48))
                .foregroundColor(.accentColor)
            
            VStack(spacing: 6) {
                Text("输入 6 位验证码")
                    .font(.system(size: 19, weight: .bold))
                Text(manager.twoFactorMethod == "sms"
                     ? "已向您的受信任手机号发送短信验证码，请输入 6 位数字"
                     : "Apple ID 已向您的受信任设备发送验证码，收不到弹窗可切换为短信验证")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }

            // 验证方式切换：受信任设备弹窗 / 短信验证
            HStack(spacing: 10) {
                Button {
                    manager.resendTrustedDeviceTwoFactor()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "iphone.radiowaves.left.and.right")
                        Text("设备弹窗")
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(manager.twoFactorMethod == "trusteddevice" ? Color.accentColor.opacity(0.16) : Color(UIColor.secondarySystemGroupedBackground))
                    .foregroundColor(manager.twoFactorMethod == "trusteddevice" ? .accentColor : .secondary)
                    .cornerRadius(9)
                }
                .disabled(manager.isSendingTwoFactorCode || manager.isProcessing)

                if manager.twoFactorTrustedPhones.count > 1 {
                    Menu {
                        ForEach(manager.twoFactorTrustedPhones, id: \.id) { phone in
                            Button(phone.display) {
                                manager.requestTwoFactorSMS(phoneID: phone.id)
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "message.fill")
                            Text(manager.isSendingTwoFactorCode ? "发送中..." : "短信验证")
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(manager.twoFactorMethod == "sms" ? Color.accentColor.opacity(0.16) : Color(UIColor.secondarySystemGroupedBackground))
                        .foregroundColor(manager.twoFactorMethod == "sms" ? .accentColor : .secondary)
                        .cornerRadius(9)
                    }
                    .disabled(manager.isSendingTwoFactorCode || manager.isProcessing)
                } else {
                    Button {
                        manager.requestTwoFactorSMS()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "message.fill")
                            Text(manager.isSendingTwoFactorCode ? "发送中..." : (manager.twoFactorMethod == "sms" ? "重发短信" : "改用短信验证"))
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(manager.twoFactorMethod == "sms" ? Color.accentColor.opacity(0.16) : Color(UIColor.secondarySystemGroupedBackground))
                        .foregroundColor(manager.twoFactorMethod == "sms" ? .accentColor : .secondary)
                        .cornerRadius(9)
                    }
                    .disabled(manager.isSendingTwoFactorCode || manager.isProcessing)
                }
            }
            .onAppear {
                manager.loadTwoFactorTrustedPhones()
            }
            
            TextField("000000", text: $manager.twoFactorCode)
                .focused($is2FAFocused)
                .font(.system(size: 34, weight: .bold, design: .monospaced))
                .multilineTextAlignment(.center)
                .keyboardType(.numberPad)
                .padding(.vertical, 16)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(14)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                )
                .padding(.horizontal, 28)
            
            VStack(spacing: 7) {
                if manager.statusMessage.contains("过期") || manager.statusMessage.contains("失效") || manager.statusMessage.contains("新验证码") || manager.statusMessage.contains("不正确") || manager.statusMessage.contains("重新获取") {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(manager.statusMessage)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.12))
                    .cornerRadius(8)
                }
                
                Text("💡 请留意屏幕弹出的官方「Apple ID 登录请求」6 位验证码")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.accentColor)
                Text("若当前设备未直接弹窗，请查看您的其他受信任设备 (iPad/Mac/Apple Watch)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 28)
                .onChange(of: manager.twoFactorCode) { newValue in
                    let filtered = newValue.filter { $0.isNumber }
                    if filtered.count > 6 {
                        manager.twoFactorCode = String(filtered.prefix(6))
                    } else if filtered != newValue {
                        manager.twoFactorCode = filtered
                    }
                    if filtered.count == 6 && !manager.isProcessing {
                        manager.submitTwoFactorCode()
                    }
                }
            
            Button(action: {
                manager.submitTwoFactorCode()
            }) {
                HStack {
                    Spacer()
                    if manager.isProcessing {
                        ProgressView().progressViewStyle(CircularProgressViewStyle(tint: .white))
                        Text("正在验证...")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                    } else {
                        Text("提交验证码")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    Spacer()
                }
                .frame(height: 48)
                .background(manager.twoFactorCode.count == 6 && !manager.isProcessing ? Color.accentColor : Color(UIColor.systemGray4))
                .cornerRadius(12)
            }
            .disabled(manager.twoFactorCode.count < 6 || manager.isProcessing)
            .padding(.horizontal, 28)
            
            Button(action: {
                manager.cancelTwoFactor()
            }) {
                Text("返回重新输入账号密码")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.secondary)
            }
            
            // 贴士
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundColor(.blue)
                    .font(.system(size: 13))
                Text("安全提示：验证码仅用于向 Apple 换取开发者签名会话 Token，本地绝不保存您的密码。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(12)
            .padding(.horizontal, 20)
            .padding(.top, 6)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
    }
    
    @ViewBuilder
    private var loginCredentialsContentView: some View {
        VStack(spacing: 20) {
            // 账号输入卡片
            VStack(spacing: 0) {
                TextField("Apple ID 账号邮箱", text: $inputAppleID)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .keyboardType(.emailAddress)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                
                Divider().padding(.horizontal, 16)
                
                SecureField("Apple ID 密码", text: $inputPassword)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
            }
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(14)
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.primary.opacity(0.04), lineWidth: 0.5)
            )
            
            // 💡 极速直登小贴士
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "lightbulb.fill")
                    .font(.system(size: 13))
                    .foregroundColor(.orange)
                    .padding(.top, 1)
                Text("登录提示：系统会自动向您的 Apple 账户受信任设备推送官方 6 位验证码弹窗，请在收到后填入。")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
            .padding(.horizontal, 4)
            
            // 当前生效的 Anisette 服务器卡片 (点击快速打开全功能配置弹窗)
            Button {
                showingAnisetteConfigModal = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "macmini.fill")
                        .font(.system(size: 22))
                        .foregroundColor(.accentColor)
                    
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(manager.config.anisetteMode.title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.primary)
                            Text("当前引擎")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.accentColor.opacity(0.1))
                                .cornerRadius(4)
                        }
                        
                        Text(manager.config.anisetteServerURL.isEmpty ? "尚未配置 Anisette 服务器" : "穿透节点: \(URL(string: manager.config.anisetteServerURL)?.host ?? manager.config.anisetteServerURL)")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    
                    Spacer()
                    
                    HStack(spacing: 2) {
                        Text("切换")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
                .padding(14)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(14)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.primary.opacity(0.04), lineWidth: 0.5)
                )
            }
            .buttonStyle(PlainButtonStyle())
            
            // 实时登录进度指示卡片 (当登录进行中时直接在此窗口显示)
            if manager.isLoggingInApple {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        ProgressView()
                            .scaleEffect(0.85)
                        Text(manager.statusMessage.isEmpty ? "正在连接苹果服务器并进行开发者签名认证..." : manager.statusMessage)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.accentColor)
                            .lineLimit(2)
                        Spacer()
                    }
                    ProgressView(value: manager.progress, total: 1.0)
                        .progressViewStyle(LinearProgressViewStyle())
                }
                .padding(14)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(14)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.accentColor.opacity(0.18), lineWidth: 1)
                )
            }
            
            // 登录按钮
            Button(action: {
                guard !manager.isLoggingInApple else { return }
                let aid = inputAppleID.trimmingCharacters(in: .whitespacesAndNewlines)
                let pwd = inputPassword.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !aid.isEmpty else {
                    manager.alertMessage = "请先填写 Apple ID 账号邮箱"
                    manager.showingAlert = true
                    return
                }
                guard !pwd.isEmpty else {
                    manager.alertMessage = "请先填写 Apple ID 密码"
                    manager.showingAlert = true
                    return
                }
                
                manager.loginAppleID(appleID: aid, password: pwd) { success, _ in
                    // 🌟 只要有了最终结果（无论成功还是失败），立即关闭登录窗口
                    DispatchQueue.main.async {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }) {
                HStack(spacing: 8) {
                    Spacer()
                    if manager.isLoggingInApple {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(0.9)
                        Text("登录中...")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                    } else {
                        Text("登录")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    Spacer()
                }
                .frame(height: 48)
                .background(canLogin && !manager.isLoggingInApple ? Color.accentColor : Color(UIColor.systemGray4))
                .cornerRadius(12)
            }
            .disabled(!canLogin || manager.isLoggingInApple)
            .padding(.top, 4)
            
            // 提示卡片
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle")
                    .foregroundColor(.secondary)
                    .font(.system(size: 13))
                Text("提示：登录成功后将自动配置内置沙盒容器免 JIT 证书；若账号开启了双重认证，请留意受信任设备弹窗并填入 6 位验证码。")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 4)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
    }
    
    private var canLogin: Bool {
        !inputAppleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !inputPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
