//
//  ThreeAppBypassSettingsSection.swift
//  Gnoix
//
//  无界面 3 App 自动突破插件的宿主设置区：
//  - 仅提供自动突破/Profile 联网开关与运行状态，不提供插件主 Tab
//  - 安装被免费 Apple ID 3 应用限制拦截时由宿主自动调用插件执行并重试
//

import SwiftUI
import UIKit
import GnoixPluginKit

struct ThreeAppBypassSettingsSection: View {
    @ObservedObject var manager = AutoSignManager.shared

    @State private var providerAvailable = false
    @State private var status: GnoixThreeAppBypassStatus?
    @State private var isRefreshing = false
    @State private var refreshMessage: String?
    @State private var showingExitConfirm = false
    @AppStorage("GnoixThreeAppProfileBaseURL") private var customProfileBase: String = ""

    private var provider: GnoixThreeAppBypassProviding? {
        GnoixPluginCapabilityRegistry.shared.currentThreeAppBypassProvider()
    }

    var body: some View {
        Group {
            if providerAvailable {
                GnoixGroupedCard(
                    title: "3 App 自动突破",
                    footer: "基于 lara-f2 最小内核读写/沙盒逃逸链路，仅移除免费 Profile 的 3 应用限制标记；内核漏洞操作可能触发重启，请仅在受支持系统上使用。"
                ) {
                    autoToggleRow
                    GnoixRowDivider(leadingInset: 56)
                    networkToggleRow
                    GnoixRowDivider(leadingInset: 56)
                    statusRow
                    if let status, status.isSessionExploited {
                        GnoixRowDivider(leadingInset: 56)
                        sessionExploitedRow
                    }
                    if let refreshMessage, !refreshMessage.isEmpty {
                        GnoixRowDivider(leadingInset: 56)
                        Text(refreshMessage)
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                    }
                    GnoixRowDivider(leadingInset: 56)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("自定义 Profile 镜像（可选）")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.primary)
                        TextField("https://example.com/v1", text: $customProfileBase)
                            .font(.system(size: 12, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        Text("留空使用 lara-f2 官方镜像；自定义地址仍会用内置 Ed25519 公钥验签，不匹配的 Profile 不会生效。")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                }
                .confirmationDialog(
                    "退出 Gnoix？",
                    isPresented: $showingExitConfirm,
                    titleVisibility: .visible
                ) {
                    Button("退出 Gnoix", role: .destructive) {
                        exit(0)
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("退出后需要重新打开 Gnoix；这会结束当前进程级沙盒逃逸状态，恢复宿主正常沙盒隔离。")
                }
            }
        }
        .onAppear {
            refreshStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: .gnoixPluginCapabilitiesDidChange)) { _ in
            refreshStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: .gnoixThreeAppBypassStatusDidChange)) { _ in
            refreshStatus()
        }
    }

    // MARK: - Rows

    private var autoToggleRow: some View {
        Toggle(isOn: Binding(
            get: { manager.config.autoThreeAppBypassEnabled },
            set: { newValue in
                manager.config.autoThreeAppBypassEnabled = newValue
                manager.saveConfig()
            }
        )) {
            rowLabel(
                icon: "bolt.shield.fill",
                color: .orange,
                title: "安装超过限制时自动突破",
                subtitle: "检测到免费 Apple ID 3 应用上限时自动执行并重试安装"
            )
        }
        .tint(.orange)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var networkToggleRow: some View {
        Toggle(isOn: Binding(
            get: { manager.config.allowThreeAppBypassProfileNetwork },
            set: { newValue in
                manager.config.allowThreeAppBypassProfileNetwork = newValue
                manager.saveConfig()
            }
        )) {
            rowLabel(
                icon: "arrow.down.circle.fill",
                color: .blue,
                title: "自动联网获取签名 Profile",
                subtitle: "缓存缺失/失效时从 lara-f2 获取并验签；关闭后仅用本地缓存"
            )
        }
        .tint(.blue)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var statusRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                GnoixSoftIconBadge(
                    icon: status?.profileReady == true ? "checkmark.shield.fill" : "exclamationmark.shield.fill",
                    color: status?.profileReady == true ? .green : .orange,
                    size: 30,
                    iconSize: 13.5,
                    cornerRadius: 8.5
                )
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("插件状态")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.primary)
                        Spacer(minLength: 4)
                        statusBadge
                    }
                    if let status {
                        Text("\(status.machine) / \(status.build) · \(status.kernelUUID.prefix(8))…")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(.secondary)
                        Text(status.profileMessage)
                            .font(.system(size: 11.5))
                            .foregroundColor(status.profileReady ? .secondary : .orange)
                            .fixedSize(horizontal: false, vertical: true)
                        if let last = status.lastResultMessage, !last.isEmpty {
                            Text("最近结果：\(last)")
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !status.recentLogs.isEmpty {
                            Text(status.recentLogs.suffix(4).joined(separator: "\n"))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                                .lineLimit(6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        Text("正在读取插件状态...")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                    }
                }
            }

            HStack(spacing: 8) {
                Button {
                    refreshProfile()
                } label: {
                    HStack(spacing: 5) {
                        if isRefreshing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        Text(isRefreshing ? "刷新中..." : "刷新 Profile")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.blue.opacity(0.12), in: Capsule())
                    .foregroundColor(.blue)
                }
                .buttonStyle(GnoixPressButtonStyle())
                .disabled(isRefreshing || status?.isRunning == true)

                if status?.isRunning == true {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("正在执行突破...")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var sessionExploitedRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundColor(.orange)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text("本次运行已执行内核突破")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.orange)
                    Text("宿主进程当前处于沙盒逃逸状态；建议安装完成后退出并重启 Gnoix 以恢复沙盒隔离。")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button(role: .destructive) {
                showingExitConfirm = true
            } label: {
                Text("退出 Gnoix 以还原沙盒")
                    .font(.system(size: 12.5, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.bordered)
            .tint(.orange)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var statusBadge: some View {
        let (text, color): (String, Color) = {
            guard let status else { return ("检查中", .secondary) }
            if status.isRunning { return ("执行中", .blue) }
            if status.profileReady { return ("已就绪", .green) }
            return ("未就绪", .orange)
        }()
        return Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.12))
            .clipShape(Capsule())
    }

    private func rowLabel(icon: String, color: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            GnoixSoftIconBadge(
                icon: icon,
                color: color,
                size: 30,
                iconSize: 13.5,
                cornerRadius: 8.5
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.primary)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Actions

    private func refreshStatus() {
        let currentProvider = provider
        providerAvailable = currentProvider != nil
        if let currentProvider {
            status = currentProvider.status()
        } else {
            status = nil
        }
    }

    private func refreshProfile() {
        guard let provider, !isRefreshing else { return }
        isRefreshing = true
        refreshMessage = nil
        Task {
            do {
                let updated = try await provider.refreshProfile(allowNetwork: true)
                await MainActor.run {
                    status = updated
                    isRefreshing = false
                    refreshMessage = updated.profileMessage
                }
            } catch {
                await MainActor.run {
                    isRefreshing = false
                    refreshMessage = "刷新失败：\(error.localizedDescription)"
                    status = provider.status()
                }
            }
        }
    }
}
