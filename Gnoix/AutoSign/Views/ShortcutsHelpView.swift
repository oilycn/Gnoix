import SwiftUI

/// 快捷指令自动续签指引
struct ShortcutsHelpView: View {
    @Environment(\.presentationMode) var presentationMode
    /// 备用续签 URL：已配置快捷指令安全密钥时自动带上 secret 参数，与 ShortcutsRouteHandler 的鉴权校验保持一致
    var renewURLString: String {
        let secret = AutoSignConfig.loadCurrent().shortcutsSecretKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty,
              let encoded = secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return "gnoix://autosign/renew"
        }
        return "gnoix://autosign/renew?secret=\(encoded)"
    }

    /// 是否已启用快捷指令安全密钥（用于在备用 URL 附近展示防外传提示）
    var shortcutsSecretEnabled: Bool {
        !AutoSignConfig.loadCurrent().shortcutsSecretKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // 1. 原生快捷指令配置步骤（推荐）
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            Image(systemName: "bolt.circle.fill")
                                .font(.system(size: 18))
                                .foregroundColor(.blue)
                            Text("原生快捷指令后台续签")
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

                        Text("Gnoix 已内置系统级快捷指令（无需打开 App 即可后台静默续签），按以下步骤配置：")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)

                        VStack(alignment: .leading, spacing: 8) {
                            stepRow(index: "1", text: "打开系统「快捷指令」App，新建快捷指令或自动化")
                            stepRow(index: "2", text: "搜索并选择「Gnoix」→「一键续签全部已安装应用」")
                            stepRow(index: "3", text: "点击指令中的「执行阶段」参数，按需选择续签模式")
                        }

                        Button {
                            if let url = URL(string: "shortcuts://") {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            HStack {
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
                        .padding(.top, 2)
                    }
                    .padding(16)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(14)

                    // 2. 参数说明
                    VStack(alignment: .leading, spacing: 10) {
                        Text("「执行阶段」参数说明")
                            .font(.system(size: 14, weight: .bold))

                        phaseRow(
                            title: "完整一键续签（默认）",
                            desc: "联网申请并自动注入描述文件，适合 Wi-Fi 或常规自动化定时续签"
                        )
                        Divider()
                        phaseRow(
                            title: "第一步：仅联网预下载描述文件",
                            desc: "免 Wi-Fi 续签前段，保持蜂窝流量开启时执行"
                        )
                        Divider()
                        phaseRow(
                            title: "第二步：仅离线卡点注入描述文件",
                            desc: "免 Wi-Fi 续签后段，关闭蜂窝流量后断网注入"
                        )
                    }
                    .padding(16)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(14)

                    // 3. URL Scheme 备用触发
                    VStack(alignment: .leading, spacing: 10) {
                        Text("URL Scheme 备用触发")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.secondary)

                        HStack {
                            Text(renewURLString)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundColor(.primary)
                            Spacer()
                            Button(action: {
                                UIPasteboard.general.string = renewURLString
                                withAnimation { copied = true }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    withAnimation { copied = false }
                                }
                            }) {
                                Text(copied ? "已复制" : "复制")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(copied ? Color.green.opacity(0.15) : Color(UIColor.tertiarySystemFill))
                                    .foregroundColor(copied ? .green : .primary)
                                    .cornerRadius(8)
                            }
                        }

                        if shortcutsSecretEnabled {
                            Text("已启用安全密钥：上方链接已自动带上 secret 参数，请勿将此链接外传。")
                                .font(.system(size: 11.5))
                                .foregroundColor(.orange)
                        }
                    }
                    .padding(14)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(14)
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 24)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("自动续签")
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

    private func stepRow(index: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(index)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.blue)
                .frame(width: 18, height: 18)
                .background(Color.blue.opacity(0.12))
                .clipShape(Circle())
            Text(text)
                .font(.system(size: 13))
                .foregroundColor(.primary)
        }
    }

    private func phaseRow(title: String, desc: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(.primary)
            Text(desc)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        }
    }
}
