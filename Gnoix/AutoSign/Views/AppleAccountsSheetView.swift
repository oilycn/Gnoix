import SwiftUI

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

    private var activeEmailLower: String {
        manager.displayedActiveAppleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if manager.savedAppleAccounts.isEmpty {
                        emptyStateCard
                    } else {
                        VStack(spacing: 10) {
                            ForEach(manager.savedAppleAccounts) { account in
                                accountRowCard(account)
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
                        .padding(.vertical, 13)
                        .background(Color.blue)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                    .padding(.top, 2)

                    Text("各账号独立隔离端内 Anisette 身份，互不影响；续签时自动按应用归属切号。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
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
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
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

    private var emptyStateCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "person.2.circle")
                .font(.system(size: 40, weight: .light))
                .foregroundColor(.secondary)
            Text("暂未保存 Apple ID 账号")
                .font(.system(size: 15, weight: .semibold))
            Text("点击下方按钮登录一个或多个账号，安装时可自由选择签名账号。")
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.vertical, 28)
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func accountRowCard(_ account: AppleAccountSummary) -> some View {
        let isActive = account.id == activeEmailLower && manager.isLoggedInApple
        let quotaText: String? = {
            if let used = account.appIDUsedCount, let maxQ = account.appIDMaxQuantity, maxQ > 0 {
                return "\(used)/\(maxQ)"
            }
            return nil
        }()

        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    guard !isActive else { return }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    _ = manager.switchActiveAppleAccount(email: account.email)
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill((isActive ? Color.blue : Color.secondary).opacity(0.14))
                                .frame(width: 40, height: 40)
                            Image(systemName: isActive ? "checkmark.circle.fill" : "person.crop.circle")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundColor(isActive ? .blue : .secondary)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(account.email)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            HStack(spacing: 6) {
                                Circle()
                                    .fill(account.hasGrandSlamTicket ? Color.green : Color.orange)
                                    .frame(width: 6, height: 6)

                                if let team = account.teamID, !team.isEmpty {
                                    Text(account.teamName.flatMap { $0.isEmpty ? nil : "\($0) · \(team)" } ?? team)
                                        .font(.system(size: 11.5))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                } else {
                                    Text(account.hasGrandSlamTicket ? "长效票据就绪" : "待刷新登录")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(.secondary)
                                }

                                if let quotaText {
                                    Text("ID \(quotaText)")
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundColor(.purple)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Color.purple.opacity(0.12))
                                        .clipShape(Capsule())
                                }

                                if account.hasCachedP12 {
                                    Text("已缓存证书")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundColor(.blue)
                                        .padding(.horizontal, 5.5)
                                        .padding(.vertical, 1.5)
                                        .background(Color.blue.opacity(0.10))
                                        .clipShape(Capsule())
                                }
                            }
                        }

                        Spacer(minLength: 4)

                        if isActive {
                            Text("当前")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.blue)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.blue.opacity(0.12))
                                .clipShape(Capsule())
                        }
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
                    } else {
                        Button {
                            loadTeamChoicesForActiveAccount()
                        } label: {
                            Label("切换签名 Team", systemImage: "person.2.circle")
                        }
                        .disabled(isLoadingTeamChoices)
                    }
                    Button {
                        reloginTargetEmail = account.email
                    } label: {
                        Label("重新登录刷新", systemImage: "arrow.clockwise")
                    }
                    Divider()
                    Button(role: .destructive) {
                        pendingRemoveAccount = account
                    } label: {
                        Label("移除账号", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(.secondary)
                        .padding(4)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isActive ? Color.blue.opacity(0.35) : Color.clear, lineWidth: 1)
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
