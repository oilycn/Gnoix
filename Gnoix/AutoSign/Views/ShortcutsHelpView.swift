import SwiftUI

/// 快捷指令自动续签指引
struct ShortcutsHelpView: View {
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject private var manager = AutoSignManager.shared
    @State private var copied = false

    /// 备用续签 URL：已配置快捷指令安全密钥时自动带上 secret 参数，与 ShortcutsRouteHandler 的鉴权校验保持一致
    private var renewURLString: String {
        let secret = AutoSignConfig.loadCurrent().shortcutsSecretKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty,
              let encoded = secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return "gnoix://autosign/renew"
        }
        return "gnoix://autosign/renew?secret=\(encoded)"
    }

    private var shortcutsSecretEnabled: Bool {
        !AutoSignConfig.loadCurrent().shortcutsSecretKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var pairingMode: LoopbackVPNManager.PairingChannelMode {
        LoopbackVPNManager.pairingChannelMode(manager.pairingFile)
    }

    private var pairingBadgeTitle: String {
        if manager.pairingCredentialRejected { return "凭证已失效" }
        switch pairingMode {
        case .dual: return "双协议"
        case .lockdownOnly: return "Lockdown"
        case .remoteOnly: return "RemotePairing"
        case .none: return "未导入"
        }
    }

    private var pairingBadgeColor: Color {
        if manager.pairingCredentialRejected { return .red }
        switch pairingMode {
        case .dual: return .purple
        case .lockdownOnly: return .blue
        case .remoteOnly: return .teal
        case .none: return .orange
        }
    }

    private var pairingAdviceText: String {
        if manager.pairingCredentialRejected {
            return "当前配对凭证已失效，请重新导入后再启用快捷指令自动续签。"
        }
        switch pairingMode {
        case .dual:
            return "双协议（推荐）：Wi‑Fi 或热点激活时免 VPN 一步直连；5G 未开热点时自动切 10.7.0.1 回环 VPN，请用方案二两段续签。"
        case .lockdownOnly:
            return "Lockdown（GnoixPair）：Wi‑Fi 或热点激活时免 VPN 一步直连；5G 未开热点时需开 10.7.0.1 回环 VPN，并用方案二两段续签。"
        case .remoteOnly:
            return "RemotePairing：不支持 Wi‑Fi/热点免 VPN 直连，任何网络都需开 10.7.0.1 回环 VPN；5G 请用方案二两段续签。"
        case .none:
            return "请先导入配对文件，再根据 Wi‑Fi / 热点 / 5G 环境选择下方方案。"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    pairingTipCard
                    wifiPlanCard
                    cellularTwoStageCard
                    urlFallbackCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 26)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("自动续签指引")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
        }
    }

    // MARK: - 当前配对适配建议

    private var pairingTipCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "key.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(pairingBadgeColor)
                Text("当前配对模式")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(pairingBadgeTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(pairingBadgeColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(pairingBadgeColor.opacity(0.12))
                    .clipShape(Capsule())
            }
            Text(pairingAdviceText)
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    // MARK: - 方案一：Wi-Fi / 热点一步静默续签

    private var wifiPlanCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "bolt.circle.fill")
                    .font(.system(size: 18))
                    .foregroundColor(.blue)
                Text("方案一：Wi‑Fi / 热点一步续签")
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                Text("推荐")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.blue)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.blue.opacity(0.12))
                    .clipShape(Capsule())
            }

            VStack(alignment: .leading, spacing: 8) {
                stepRow(index: "1", color: .blue, text: "打开系统「快捷指令」App，新建自动化（如每天定时 / 连上 Wi‑Fi）")
                stepRow(index: "2", color: .blue, text: "添加「Gnoix」→「一键续签全部已安装应用」")
                stepRow(index: "3", color: .blue, text: "保持默认「完整一键续签」（可按需开启「忽略阈值强制续签」）")
            }

            Text("Wi‑Fi（含同时开热点）与 5G 热点已激活网卡时，Lockdown / 双协议可直接免 VPN 一步续签；纯 RemotePairing 需先开启 10.7.0.1 回环 VPN。")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .lineSpacing(2)

            Text("另内置「查看签名与证书状态」指令，可直接返回剩余天数文本供条件判断或推送通知。")
                .font(.system(size: 12))
                .foregroundColor(.secondary)

            Button {
                if let url = URL(string: "shortcuts://") {
                    UIApplication.shared.open(url)
                }
            } label: {
                HStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "arrow.up.forward.app.fill")
                        .font(.system(size: 14))
                    Text("打开「快捷指令」App")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                }
                .foregroundColor(.white)
                .padding(.vertical, 10)
                .background(Color.blue)
                .cornerRadius(10)
            }
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    // MARK: - 方案二：5G 纯蜂窝两段全自动续签

    private var cellularTwoStageCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.teal)
                Text("方案二：5G 纯蜂窝两段续签")
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                Text("免 Wi‑Fi")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.teal)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.teal.opacity(0.12))
                    .clipShape(Capsule())
            }

            Text("5G 未开热点（或 5G 开热点但仅含 RemotePairing 凭证）时，无法后台弹窗断网，按以下顺序编排 1 条快捷指令即可全自动完成：")
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
                .lineSpacing(2)

            VStack(alignment: .leading, spacing: 8) {
                stepRow(index: "1", color: .teal, text: "开启 10.7.0.1 本地回环通道")
                stepRow(index: "2", color: .teal, text: "Gnoix「一键续签全部已安装应用」→ 选「第一步：仅联网预下载描述文件」")
                stepRow(index: "3", color: .teal, text: "系统「设定蜂窝数据」→ 关闭，再添加「等待 1 秒」")
                stepRow(index: "4", color: .teal, text: "Gnoix「一键续签全部已安装应用」→ 选「第二步：仅离线卡点注入描述文件」")
                stepRow(index: "5", color: .teal, text: "系统「设定蜂窝数据」→ 打开")
            }
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    // MARK: - URL Scheme 备用触发

    private var urlFallbackCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("URL Scheme 备用触发")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.secondary)

            HStack(spacing: 10) {
                Text(renewURLString)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Button {
                    UIPasteboard.general.string = renewURLString
                    withAnimation { copied = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        withAnimation { copied = false }
                    }
                } label: {
                    Text(copied ? "已复制" : "复制")
                        .font(.system(size: 12.5, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(copied ? Color.green.opacity(0.15) : Color(UIColor.tertiarySystemFill))
                        .foregroundColor(copied ? .green : .primary)
                        .cornerRadius(8)
                }
            }

            Text("可选参数：force=true（忽略阈值）、phase=preFetchOnly / injectOnly（分段执行）。")
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)

            if shortcutsSecretEnabled {
                Text("已启用安全密钥：上方链接已自动带上 secret 参数，请勿外传。")
                    .font(.system(size: 11.5))
                    .foregroundColor(.orange)
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    private func stepRow(index: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(index)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(color)
                .frame(width: 18, height: 18)
                .background(color.opacity(0.12))
                .clipShape(Circle())
            Text(text)
                .font(.system(size: 13))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
