import SwiftUI

/// 多 Apple ID 共享确定性色调表（管理面板、安装弹窗、桌面列表颜色完全统一）
enum AppleAccountPalette {
    static func tintColor(forIndex index: Int) -> Color {
        switch abs(index) % 5 {
        case 0: return .blue
        case 1: return .purple
        case 2: return .teal
        case 3: return .orange
        default: return .pink
        }
    }

    static func gradientColors(forIndex index: Int) -> [Color] {
        switch abs(index) % 5 {
        case 0: return [.blue, .cyan]
        case 1: return [.purple, .indigo]
        case 2: return [.teal, .mint]
        case 3: return [.orange, .pink]
        default: return [.pink, .purple]
        }
    }

    static func tintColor(forEmail email: String) -> Color {
        tintColor(forIndex: AppleAccountSummary.stableColorIndex(for: email))
    }

    static func gradientColors(forEmail email: String) -> [Color] {
        gradientColors(forIndex: AppleAccountSummary.stableColorIndex(for: email))
    }
}

/// 多 Apple ID 账号管理面板（支持添加、免密秒切、重新登录刷新与移除账号）
struct AppleAccountsSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = AutoSignManager.shared

    @State private var showingAddAccount = false
    @State private var reloginTargetEmail: String? = nil
    @State private var pendingRemoveAccount: AppleAccountSummary? = nil
    @State private var teamPickerTeams: [ALTTeam] = []
    @State private var showingTeamPickerSheet = false
    @State private var isLoadingTeamChoices = false
    @State private var teamFetchErrorMessage: String? = nil
    @State private var hostTeamIDLower: String = ""

    private var activeEmailLower: String {
        manager.displayedActiveAppleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 一次性统计各账号名下的活跃 Apple ID 托管应用数量，避免在 ForEach 内重复遍历
    private var appCountsSnapshot: (byEmail: [String: Int], totalActive: Int) {
        var counts: [String: Int] = [:]
        var total = 0
        for app in manager.sideloadedApps where !app.isInactive && manager.signingRoute(for: app) == .appleID {
            total += 1
            if let email = manager.resolveOwningAccountEmail(for: app)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !email.isEmpty {
                counts[email, default: 0] += 1
            } else if let signed = app.signedAppleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      !signed.isEmpty {
                counts[signed, default: 0] += 1
            }
        }
        return (counts, total)
    }

    var body: some View {
        let counts = appCountsSnapshot
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if !manager.savedAppleAccounts.isEmpty {
                        accountPoolSummaryCard(totalManagedApps: counts.totalActive)
                    }

                    if manager.isProcessing {
                        HStack(spacing: 8) {
                            Image(systemName: "hourglass")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(.orange)
                            Text("当前有签名/续签任务进行中，暂不可切换或移除账号")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.orange)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.orange.opacity(0.11))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.orange.opacity(0.24), lineWidth: 0.7)
                        )
                    }

                    if manager.savedAppleAccounts.isEmpty {
                        emptyStateCard
                    } else {
                        VStack(spacing: 10) {
                            ForEach(manager.savedAppleAccounts) { account in
                                accountRowCard(
                                    account,
                                    installedCount: counts.byEmail[account.id] ?? 0
                                )
                            }
                        }
                    }

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        showingAddAccount = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 16, weight: .semibold))
                            Text("添加新 Apple ID 账号")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13.5)
                        .background(
                            LinearGradient(
                                colors: [.blue, .indigo],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                    .padding(.top, 2)

                    HStack(spacing: 6) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary.opacity(0.8))
                        Text("各账号独立隔离端内 Anisette 身份，续签自动按应用归属切号。")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(GnoixDS.cardSurface.opacity(0.75)))
                    .padding(.top, 2)

                    if let teamError = teamFetchErrorMessage {
                        Text(teamError)
                            .font(.system(size: 11.5))
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
            .gnoixAmbientBackground(tint: .blue)
            .navigationTitle("Apple ID 账号管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
            .onAppear {
                manager.refreshSavedAppleAccounts()
                hostTeamIDLower = (GnoixContainerManager.getHostProvisioningProfileDetails().teamId ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if manager.isLoggedInApple && !manager.isProcessing {
                    let activeSummary = manager.savedAppleAccounts.first { $0.id == activeEmailLower }
                    if activeSummary?.appIDUsedCount == nil || manager.registeredAppIDs.isEmpty {
                        Task {
                            _ = await manager.fetchAccountAppIDs()
                        }
                    }
                }
            }
            .sheet(isPresented: $showingAddAccount) {
                AppleLoginSheetView(isAddingAccount: true)
            }
            .sheet(isPresented: Binding(
                get: { reloginTargetEmail != nil },
                set: { if !$0 { reloginTargetEmail = nil } }
            )) {
                AppleLoginSheetView(isAddingAccount: true, prefillAppleID: reloginTargetEmail)
            }
            .confirmationDialog(
                "移除 Apple ID 账号？",
                isPresented: Binding(
                    get: { pendingRemoveAccount != nil },
                    set: { if !$0 { pendingRemoveAccount = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let target = pendingRemoveAccount {
                    Button("移除 \(target.email)", role: .destructive) {
                        pendingRemoveAccount = nil
                        manager.removeSavedAppleAccount(email: target.email)
                    }
                }
                Button("取消", role: .cancel) {
                    pendingRemoveAccount = nil
                }
            } message: {
                Text("将清除该账号在本机保存的登录票据与证书缓存；已安装在桌面上的应用不会立即卸载。")
            }
            .sheet(isPresented: $showingTeamPickerSheet) {
                TeamPickerSheetView(
                    teams: teamPickerTeams,
                    selectedTeamID: manager.rememberedTeamIDForCurrentAccount,
                    onSelect: { team in
                        manager.rememberTeamSelection(team)
                        if !manager.config.appleID.isEmpty {
                            AppleAccountStore.shared.upsertFromActiveSession(
                                email: manager.config.appleID,
                                teamID: team.identifier,
                                teamName: team.name
                            )
                        }
                        manager.refreshSavedAppleAccounts()
                        showingTeamPickerSheet = false
                    },
                    onCancel: {
                        showingTeamPickerSheet = false
                    }
                )
            }
        }
    }

    // MARK: - 资源池总览卡片

    private func accountPoolSummaryCard(totalManagedApps: Int) -> some View {
        let accounts = manager.savedAppleAccounts
        let totalUsed = accounts.reduce(0) { sum, acct in
            let maxQ = (acct.appIDMaxQuantity ?? 0) > 0 ? acct.appIDMaxQuantity! : 10
            let used = min(maxQ, max(0, acct.appIDUsedCount ?? 0))
            return sum + used
        }
        let totalMax = accounts.reduce(0) { sum, acct in
            let maxQ = acct.appIDMaxQuantity ?? 0
            return sum + (maxQ > 0 ? maxQ : 10)
        }
        let hasAnyQuota = accounts.contains { ($0.appIDUsedCount ?? -1) >= 0 && ($0.appIDMaxQuantity ?? 0) > 0 }

        return HStack(spacing: 0) {
            summaryMetric(
                title: "已保存账号",
                value: "\(accounts.count)",
                tint: .blue
            )
            Divider().frame(height: 30).opacity(0.45)
            summaryMetric(
                title: "托管应用",
                value: "\(totalManagedApps)",
                tint: .purple
            )
            Divider().frame(height: 30).opacity(0.45)
            summaryMetric(
                title: "ID 总配额",
                value: hasAnyQuota ? "\(totalUsed)/\(totalMax)" : "待同步",
                tint: .teal
            )
        }
        .padding(.vertical, 13)
        .gnoixCard(radius: GnoixDS.cardRadius)
    }

    private func summaryMetric(title: String, value: String, tint: Color) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .foregroundColor(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var emptyStateCard: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.blue.opacity(0.10))
                    .frame(width: 66, height: 66)
                Image(systemName: "person.2.badge.plus")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundColor(.blue)
            }
            Text("暂未保存 Apple ID 账号")
                .font(.system(size: 15.5, weight: .semibold))
            Text("点击下方按钮登录一个或多个账号，安装时可自由选择签名账号。")
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.vertical, 30)
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity)
        .gnoixCard(radius: GnoixDS.cardRadius)
    }

    private func accountRowCard(_ account: AppleAccountSummary, installedCount: Int) -> some View {
        let isActive = account.id == activeEmailLower && manager.isLoggedInApple
        let isHostTeam = !hostTeamIDLower.isEmpty
            && (account.teamID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == hostTeamIDLower)
        let avatarColors = AppleAccountPalette.gradientColors(forIndex: account.colorIndex)
        let accountTint = AppleAccountPalette.tintColor(forIndex: account.colorIndex)

        let clampedUsed: Int? = {
            guard let used = account.appIDUsedCount, let maxQ = account.appIDMaxQuantity, maxQ > 0 else { return nil }
            return min(maxQ, max(0, used))
        }()
        let quotaRatio: Double? = {
            guard let used = clampedUsed, let maxQ = account.appIDMaxQuantity, maxQ > 0 else { return nil }
            return min(1.0, max(0.0, Double(used) / Double(maxQ)))
        }()
        let quotaColor: Color = {
            guard let ratio = quotaRatio else { return .secondary }
            if ratio >= 0.9 { return .red }
            if ratio >= 0.7 { return .orange }
            return .green
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button {
                    guard !isActive, !manager.isProcessing else { return }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    _ = manager.switchActiveAppleAccount(email: account.email)
                } label: {
                    HStack(spacing: 12) {
                        ZStack(alignment: .bottomTrailing) {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: avatarColors,
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .frame(width: 42, height: 42)
                                .overlay(
                                    Text(account.initialLetter)
                                        .font(.system(size: 18, weight: .bold, design: .rounded))
                                        .foregroundColor(.white)
                                )

                            if isActive {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundColor(.blue)
                                    .background(Circle().fill(Color(UIColor.secondarySystemGroupedBackground)).padding(1.5))
                                    .offset(x: 3, y: 3)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Text(account.email)
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if isActive {
                                    Text("当前")
                                        .font(.system(size: 10, weight: .bold))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundColor(.blue)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Color.blue.opacity(0.12))
                                        .clipShape(Capsule())
                                }

                                if isHostTeam {
                                    Text("宿主")
                                        .font(.system(size: 10, weight: .bold))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundColor(.purple)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Color.purple.opacity(0.12))
                                        .clipShape(Capsule())
                                }
                            }

                            HStack(spacing: 6) {
                                Circle()
                                    .fill(account.hasGrandSlamTicket ? Color.green : Color.orange)
                                    .frame(width: 6, height: 6)

                                if let team = account.teamID, !team.isEmpty {
                                    Text(account.teamName.flatMap { $0.isEmpty ? nil : "\($0) · \(team)" } ?? team)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                } else {
                                    Text(account.hasGrandSlamTicket ? "长效票据就绪" : "待刷新登录")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                }

                                if installedCount > 0 {
                                    Text("\(installedCount) 个应用")
                                        .font(.system(size: 10, weight: .semibold))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundColor(accountTint)
                                        .padding(.horizontal, 5.5)
                                        .padding(.vertical, 1.5)
                                        .background(accountTint.opacity(0.11))
                                        .clipShape(Capsule())
                                }

                                if account.hasCachedP12 {
                                    Image(systemName: "checkmark.seal.fill")
                                        .font(.system(size: 10.5))
                                        .foregroundColor(.blue.opacity(0.85))
                                        .accessibilityLabel("已缓存证书")
                                }
                            }
                        }

                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Menu {
                    if !isActive {
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            _ = manager.switchActiveAppleAccount(email: account.email)
                        } label: {
                            Label("切换到此账号", systemImage: "arrow.left.arrow.right")
                        }
                        .disabled(manager.isProcessing)
                    } else {
                        Button {
                            loadTeamChoicesForActiveAccount()
                        } label: {
                            Label("切换签名 Team", systemImage: "person.2.circle")
                        }
                        .disabled(isLoadingTeamChoices || manager.isProcessing)
                    }
                    Button {
                        reloginTargetEmail = account.email
                    } label: {
                        Label("重新登录刷新", systemImage: "arrow.clockwise")
                    }
                    .disabled(manager.isProcessing)
                    Divider()
                    Button(role: .destructive) {
                        pendingRemoveAccount = account
                    } label: {
                        Label("移除账号", systemImage: "trash")
                    }
                    .disabled(manager.isProcessing)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundColor(.secondary)
                        .padding(4)
                }
            }

            if let used = clampedUsed, let maxQ = account.appIDMaxQuantity, maxQ > 0, let ratio = quotaRatio {
                HStack(spacing: 10) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.08))
                            Capsule()
                                .fill(quotaColor)
                                .frame(width: max(4, geo.size.width * ratio))
                        }
                    }
                    .frame(height: 4)

                    Text("ID \(used)/\(maxQ)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(quotaColor)
                }
                .padding(.leading, 54)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12.5)
        .gnoixCard(radius: GnoixDS.cardRadius)
        .overlay(
            RoundedRectangle(cornerRadius: GnoixDS.cardRadius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: isActive ? [Color.blue.opacity(0.55), Color.cyan.opacity(0.35)] : [.clear, .clear],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: isActive ? 1.2 : 0
                )
        )
    }

    private func loadTeamChoicesForActiveAccount() {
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
}
