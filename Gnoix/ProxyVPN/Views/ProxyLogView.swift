import SwiftUI
import UIKit

/// 脱敏代理运行日志查看器：仅保存最近 512KB，通过 IPC 从扩展读取。
public struct ProxyLogView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = ProxyVPNManager.shared
    @State private var copiedHint = false

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            ProxyTopBar(
                leadingSystemName: "chevron.left",
                leadingAccessibilityLabel: "返回，运行日志",
                leadingAction: { dismiss() }
            ) {
                HStack(spacing: 8) {
                    Button {
                        Task { await manager.refreshLogs() }
                    } label: {
                        ProxyCircleIconLabel(systemName: "arrow.clockwise", size: 32, iconSize: 12)
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                    .accessibilityLabel("刷新日志")

                    Button {
                        UIPasteboard.general.string = manager.logs.joined(separator: "\n")
                        copiedHint = true
                    } label: {
                        ProxyCircleIconLabel(systemName: copiedHint ? "checkmark" : "doc.on.doc", size: 32, iconSize: 12)
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                    .disabled(manager.logs.isEmpty)
                    .accessibilityLabel("复制日志")

                    Button {
                        Task { await manager.clearLogs() }
                    } label: {
                        ProxyCircleIconLabel(systemName: "trash", size: 32, iconSize: 12)
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                    .disabled(manager.logs.isEmpty)
                    .accessibilityLabel("清空日志")
                }
            }

            ScrollView {
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "eye.slash.fill")
                        .font(.system(size: 12.5))
                        .foregroundColor(.teal)
                    Text("敏感字段（UUID、密码、Reality 公钥、订阅 token）均已在本地自动脱敏。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(12)
                .gnoixCard(radius: 12, tintWash: .teal)

                if manager.logs.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.plaintext")
                            .font(.system(size: 28))
                            .foregroundColor(.secondary)
                        Text("暂无隧道运行日志")
                            .font(.system(size: 14.5, weight: .semibold))
                        Text("启动内置代理后，连接事件、TUN 参数与内存占用的脱敏日志将显示在此处。")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(28)
                    .gnoixCard(radius: GnoixDS.cardRadius)
                } else {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(manager.logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(lineColor(line))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(14)
                    .gnoixCard(radius: GnoixDS.cardRadius)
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
        .onAppear {
            Task { await manager.refreshLogs() }
        }
    }

    private func lineColor(_ line: String) -> Color {
        if line.contains("❌") || line.localizedCaseInsensitiveContains("error") {
            return .red
        }
        if line.contains("⚠️") || line.localizedCaseInsensitiveContains("warn") {
            return .orange
        }
        if line.contains("✅") {
            return .green
        }
        return .primary
    }
}
