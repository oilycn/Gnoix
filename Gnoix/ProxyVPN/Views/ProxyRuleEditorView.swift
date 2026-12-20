import SwiftUI

/// 分流规则页面：展示内置基础分流说明，并管理用户自定义的简洁域名 / IP 规则。
public struct ProxyRuleEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = ProxyVPNManager.shared

    @State private var showingAddRuleSheet = false

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            ProxyTopBar(
                leadingSystemName: "chevron.left",
                leadingAccessibilityLabel: "返回，分流规则",
                leadingAction: { dismiss() }
            ) {
                Button {
                    showingAddRuleSheet = true
                } label: {
                    ProxyCircleIconLabel(systemName: "plus", iconSize: 15)
                }
                .buttonStyle(GnoixPressButtonStyle())
                .accessibilityLabel("添加分流规则")
            }

            ScrollView {
            VStack(spacing: 14) {
                GnoixGroupedCard(title: "Gnoix 内置基础分流") {
                    builtInRow(
                        icon: "house.fill",
                        color: .green,
                        title: "局域网与私有 IP 直连",
                        subtitle: manager.settings.bypassLANAndPrivate ? "已开启：10.0.0.0/8、172.16/12、192.168/16 等" : "已关闭（不推荐）"
                    )

                    GnoixRowDivider(leadingInset: 52)

                    builtInRow(
                        icon: "map.fill",
                        color: .orange,
                        title: "中国大陆域名与 IP 直连",
                        subtitle: manager.settings.domesticDirectEnabled ? "已开启：内置 geosite-cn.srs 与 geoip-cn.srs（规则模式生效）" : "已关闭"
                    )
                }

                if manager.rules.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.system(size: 28))
                            .foregroundColor(.secondary)
                        Text("暂无自定义规则")
                            .font(.system(size: 14.5, weight: .semibold))
                        Text("可点击右上角 + 添加域名后缀、完整域名、关键词或 IP/CIDR 的直连 / 代理 / 拦截规则。")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(24)
                    .gnoixCard(radius: GnoixDS.cardRadius)
                } else {
                    GnoixGroupedCard(
                        title: "自定义规则 (\(manager.rules.count))",
                        footer: "匹配优先级高于内置国内/默认兜底规则；修改后会在连接状态自动热重载。"
                    ) {
                        ForEach(Array(manager.rules.enumerated()), id: \.element.id) { idx, rule in
                            if idx > 0 {
                                GnoixRowDivider(leadingInset: 52)
                            }
                            ruleRow(rule)
                        }
                    }
                }
            }
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 32)
        }
        }
        .gnoixAmbientBackground()
        .navigationTitle("")
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .sheet(isPresented: $showingAddRuleSheet) {
            ProxyAddRuleSheet()
        }
    }

    private func builtInRow(icon: String, color: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            GnoixSoftIconBadge(icon: icon, color: color, size: 30, iconSize: 14, cornerRadius: 8, isSoftTint: true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func ruleRow(_ rule: ProxyRule) -> some View {
        let actionColor: Color = {
            switch rule.action {
            case .direct: return .green
            case .proxy: return .blue
            case .reject: return .red
            }
        }()

        return HStack(spacing: 10) {
            Text(rule.action.title)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(actionColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(actionColor.opacity(0.14))
                .clipShape(Capsule())

            VStack(alignment: .leading, spacing: 2) {
                Text(rule.value)
                    .font(.system(size: 13.5, weight: .medium, design: .monospaced))
                    .foregroundColor(rule.isEnabled ? .primary : .secondary)
                    .lineLimit(1)
                Text(rule.matchType.title)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { rule.isEnabled },
                set: { _ in manager.toggleRule(rule) }
            ))
            .labelsHidden()

            Button {
                manager.deleteRule(rule)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除规则 \(rule.value)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct ProxyAddRuleSheet: View {
    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject private var manager = ProxyVPNManager.shared

    @State private var matchType: ProxyRuleMatchType = .domainSuffix
    @State private var action: ProxyRuleAction = .direct
    @State private var value: String = ""

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 14) {
                    GnoixGroupedCard(title: "新增规则") {
                        VStack(spacing: 12) {
                            HStack {
                                Text("匹配类型")
                                    .font(.system(size: 14, weight: .medium))
                                Spacer()
                                Picker("匹配类型", selection: $matchType) {
                                    ForEach(ProxyRuleMatchType.allCases) { t in
                                        Text(t.title).tag(t)
                                    }
                                }
                                .pickerStyle(.menu)
                            }

                            Divider()

                            HStack {
                                Text("命中动作")
                                    .font(.system(size: 14, weight: .medium))
                                Spacer()
                                Picker("命中动作", selection: $action) {
                                    ForEach(ProxyRuleAction.allCases) { a in
                                        Text(a.title).tag(a)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .frame(width: 190)
                            }

                            Divider()

                            TextField(matchType.placeholder, text: $value)
                                .font(.system(size: 14, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                .padding(10)
                                .background(Color(UIColor.tertiarySystemGroupedBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .padding(14)
                    }

                    Button {
                        manager.addRule(matchType: matchType, value: value, action: action)
                        presentationMode.wrappedValue.dismiss()
                    } label: {
                        Text("保存规则")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color(UIColor.tertiaryLabel) : Color.accentColor)
                            )
                    }
                    .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(16)
            }
            .gnoixAmbientBackground()
            .navigationTitle("添加分流规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("取消") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
    }
}
