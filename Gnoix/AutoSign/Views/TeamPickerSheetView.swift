import SwiftUI

/// 签名 Team 选择器（设置页改选与签名/续签前「恰时询问」共用）
/// 只负责展示与回调，不持有呈现状态：由呈现方在 onSelect / onCancel 中自行收起本页。
struct TeamPickerSheetView: View {
    /// 待选 Team 列表（来自 AppleAuthService.fetchAvailableTeams）
    let teams: [ALTTeam]
    /// 当前已选中的 Team identifier（记忆中的选择），无则为 nil
    let selectedTeamID: String?
    /// 用户点选某个 Team
    var onSelect: (ALTTeam) -> Void
    /// 用户点「取消」
    var onCancel: () -> Void
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("选择用于签名的开发者 Team。不同 Team 签出的应用互相独立：切换 Team 后，此前用其他 Team 签名的应用需要重新签名安装，描述文件无法直接续期。")
                        .font(.system(size: 12.5))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 4)
                    
                    ForEach(teams, id: \.identifier) { team in
                        teamRow(team)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("选择签名 Team")
            .navigationBarTitleDisplayMode(.inline)
            // 禁止手势下滑关闭：恰时询问模式下呈现方在等待回调，绕过 onSelect/onCancel 收起会让等待中的操作失去回应；必须经「取消」或点选明确结束
            .interactiveDismissDisabled(true)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        onCancel()
                    }
                    .font(.system(size: 15))
                }
            }
        }
    }
    
    // MARK: - 单个 Team 行
    
    @ViewBuilder
    private func teamRow(_ team: ALTTeam) -> some View {
        let isSelected = (selectedTeamID == team.identifier)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                onSelect(team)
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(team.name)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        Text(team.identifier)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    
                    Spacer()
                    
                    kindBadge(team)
                    
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.green)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            
            if team.gnoixKind == .organization {
                Text("组织 Team：签名记录对组织管理员可见，请确认符合组织政策。")
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(isSelected ? Color.green.opacity(0.45) : Color.primary.opacity(0.05), lineWidth: isSelected ? 1.2 : 0.5)
        )
    }
    
    // MARK: - 类型徽标（免费·约 7 天 / 个人付费·约 1 年 / 组织·约 1 年 / 类型未知）
    
    @ViewBuilder
    private func kindBadge(_ team: ALTTeam) -> some View {
        let (text, color): (String, Color) = {
            switch team.gnoixKind {
            case .free: return ("免费 · \(team.gnoixProfileValidityHint)", .orange)
            case .paidIndividual: return ("个人付费 · \(team.gnoixProfileValidityHint)", .green)
            case .organization: return ("组织 · \(team.gnoixProfileValidityHint)", .blue)
            case .unknown: return ("类型未知 · \(team.gnoixProfileValidityHint)", .gray)
            }
        }()
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12))
            .cornerRadius(5)
    }
}
