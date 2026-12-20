import SwiftUI

/// 订阅管理页面：添加、刷新、查看节点数与流量/到期信息。
public struct ProxySubscriptionListView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = ProxyVPNManager.shared

    @State private var showingAddSheet = false
    @State private var toastMessage: String?

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            ProxyTopBar(
                leadingSystemName: "chevron.left",
                leadingAccessibilityLabel: "返回，订阅管理",
                leadingAction: { dismiss() }
            ) {
                Button {
                    showingAddSheet = true
                } label: {
                    ProxyCircleIconLabel(systemName: "plus", iconSize: 15)
                }
                .buttonStyle(GnoixPressButtonStyle())
                .accessibilityLabel("添加订阅")
            }

            ScrollView {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    Button {
                        showingAddSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus.circle.fill")
                            Text("添加订阅")
                        }
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.accentColor)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(GnoixPressButtonStyle())

                    Button {
                        Task {
                            toastMessage = await manager.refreshAllSubscriptions()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if manager.isUpdatingSubscription {
                                ProgressView().scaleEffect(0.8)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text(manager.isUpdatingSubscription ? "更新中..." : "全部更新")
                        }
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color(UIColor.tertiarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                    .disabled(manager.isUpdatingSubscription || manager.subscriptions.isEmpty)
                }
                .padding(10)
                .gnoixCard(radius: GnoixDS.cardRadius)

                if let toastMessage, !toastMessage.isEmpty {
                    Text(toastMessage)
                        .font(.system(size: 12.5))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .gnoixCard(radius: 12, tintWash: .teal)
                }

                if manager.subscriptions.isEmpty {
                    emptyView
                } else {
                    GnoixGroupedCard(
                        title: "已添加订阅 (\(manager.subscriptions.count))",
                        footer: "订阅仅用于同步节点清单，所有分流策略均由 Gnoix 本地规则生成。"
                    ) {
                        ForEach(Array(manager.subscriptions.enumerated()), id: \.element.id) { idx, sub in
                            if idx > 0 {
                                GnoixRowDivider(leadingInset: 52)
                            }
                            subscriptionRow(sub)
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
        .sheet(isPresented: $showingAddSheet) {
            ProxyAddSubscriptionSheet { message in
                toastMessage = message
            }
        }
    }

    private func subscriptionRow(_ sub: ProxySubscription) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                GnoixSoftIconBadge(
                    icon: "antenna.radiowaves.left.and.right",
                    color: .teal,
                    size: 32,
                    iconSize: 14,
                    cornerRadius: 9,
                    isSoftTint: true
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(sub.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    HStack(spacing: 8) {
                        Text("\(sub.nodeCount) 个节点")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(.teal)
                        if let updated = sub.lastUpdatedAt {
                            Text("更新于 \(updated, style: .relative)")
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                        }
                    }
                }

                Spacer()

                Button {
                    Task {
                        let res = await manager.refreshSubscription(sub)
                        toastMessage = res.message
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.accentColor)
                        .padding(7)
                        .background(Color.accentColor.opacity(0.12))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(manager.isUpdatingSubscription)
                .accessibilityLabel("更新订阅 \(sub.name)")

                Button {
                    manager.deleteSubscription(sub)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 13.5))
                        .foregroundColor(.secondary)
                        .padding(7)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除订阅 \(sub.name)")
            }

            if let total = sub.totalBytes, total > 0 {
                let used = sub.usedBytes ?? 0
                let ratio = min(1.0, max(0.0, Double(used) / Double(total)))
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: ratio)
                        .tint(ratio > 0.85 ? .orange : .teal)
                    HStack {
                        Text("已用 \(formatBytes(used)) / \(formatBytes(total))")
                        Spacer()
                        if let exp = sub.expireTimestamp, exp > 0 {
                            let date = Date(timeIntervalSince1970: exp)
                            Text("到期 \(date, style: .date)")
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                }
                .padding(.leading, 44)
            }

            if let err = sub.lastError, !err.isEmpty {
                Text(err)
                    .font(.system(size: 11.5))
                    .foregroundColor(.orange)
                    .padding(.leading, 44)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var emptyView: some View {
        VStack(spacing: 10) {
            Image(systemName: "link.badge.plus")
                .font(.system(size: 30))
                .foregroundColor(.secondary)
            Text("暂无机场订阅")
                .font(.system(size: 15, weight: .semibold))
            Text("支持 Clash / mihomo YAML、sing-box JSON 与 Base64 订阅链接，地址仅加密保存在本机。")
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .gnoixCard(radius: GnoixDS.cardRadius)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }
}

private struct ProxyAddSubscriptionSheet: View {
    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject private var manager = ProxyVPNManager.shared

    let onComplete: (String) -> Void

    @State private var name: String = ""
    @State private var urlString: String = ""
    @State private var isLoading = false
    @State private var errorText: String?

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 14) {
                    GnoixGroupedCard(
                        title: "订阅信息",
                        footer: "订阅链接与授权凭据仅通过 GnoixVault 加密存储于本机，日志自动脱敏。"
                    ) {
                        VStack(spacing: 12) {
                            TextField("订阅名称（如 主力机场）", text: $name)
                                .font(.system(size: 14.5))
                                .padding(10)
                                .background(Color(UIColor.tertiarySystemGroupedBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                            HStack {
                                TextField("https://...", text: $urlString)
                                    .font(.system(size: 13.5, design: .monospaced))
                                    .keyboardType(.URL)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled(true)

                                Button("粘贴") {
                                    if let str = UIPasteboard.general.string {
                                        urlString = str.trimmingCharacters(in: .whitespacesAndNewlines)
                                    }
                                }
                                .font(.system(size: 12.5, weight: .semibold))
                            }
                            .padding(10)
                            .background(Color(UIColor.tertiarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .padding(14)
                    }

                    if let errorText {
                        Text(errorText)
                            .font(.system(size: 12.5))
                            .foregroundColor(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                    }

                    Button {
                        submit()
                    } label: {
                        HStack {
                            Spacer()
                            if isLoading {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                    .scaleEffect(0.85)
                                    .padding(.trailing, 4)
                            }
                            Text(isLoading ? "正在拉取..." : "保存并拉取节点")
                                .font(.system(size: 15, weight: .semibold))
                            Spacer()
                        }
                        .foregroundColor(.white)
                        .padding(.vertical, 13)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color(UIColor.tertiaryLabel) : Color.accentColor)
                        )
                    }
                    .disabled(isLoading || urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(16)
            }
            .gnoixAmbientBackground()
            .navigationTitle("添加订阅")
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

    private func submit() {
        isLoading = true
        errorText = nil
        Task {
            let res = await manager.addAndFetchSubscription(name: name, urlString: urlString)
            isLoading = false
            if res.success {
                onComplete(res.message)
                presentationMode.wrappedValue.dismiss()
            } else {
                errorText = res.message
            }
        }
    }
}
