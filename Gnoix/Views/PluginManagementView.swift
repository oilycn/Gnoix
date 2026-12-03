//
//  PluginManagementView.swift
//  Gnoix
//
//  Gnoix 插件管理界面：导入任意 .gnoixplugin / .zip / .framework、查看加载状态、启用/禁用与卸载。
//

import SwiftUI
import UniformTypeIdentifiers
import GnoixPluginKit

struct PluginManagementView: View {
    @ObservedObject private var loader = ModulePluginLoader.shared
    @State private var alertTitle: String = "提示"
    @State private var alertMessage: String = ""
    @State private var showingAlert: Bool = false
    @State private var isImporting: Bool = false
    @State private var pendingDeletePlugin: GnoixPluginRecord?

    var body: some View {
        List {
            if loader.needsRestartToApplyChanges {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.system(size: 22))
                            .foregroundColor(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Gnoix 插件变更已保存")
                                .font(.system(size: 14, weight: .semibold))
                            Text("请彻底退出并重新打开 Gnoix，以生效新的插件状态。")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Section {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.blue.opacity(0.14))
                            .frame(width: 40, height: 40)
                        Image(systemName: "puzzlepiece.extension.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(.blue)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已启用 \(loader.enabledLoadedCount) / \(loader.records.count) 个 Gnoix 插件")
                            .font(.system(size: 15, weight: .semibold))
                        Text("宿主功能插件 · 契约版本 API v\(ModulePluginLoader.apiVersion)")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 2)

                Button {
                    pickAndInstallPlugin()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.blue)
                        Text(isImporting ? "正在导入插件..." : "导入 Gnoix 插件 (.gnoixplugin / .zip)")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.primary)
                        Spacer()
                        if isImporting {
                            ProgressView()
                        }
                    }
                }
                .disabled(isImporting)
            } footer: {
                Text("Gnoix 插件用于扩展宿主自身（新增底部 Tab、设置项与播放能力），导入后需重启 Gnoix 生效。\n注入到沙盒应用里的 .dylib / .deb 是「沙盒插件」，请到「容器/自签 → 沙盒设置 → 公共沙盒插件库」或应用详情中管理，两者互不通用。")
                    .font(.system(size: 11.5))
            }

            Section {
                if loader.records.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "shippingbox")
                            .font(.system(size: 32))
                            .foregroundColor(.secondary.opacity(0.7))
                        Text("尚未安装 Gnoix 插件")
                            .font(.system(size: 15, weight: .semibold))
                        Text("宿主仅保留自签与容器沙盒核心，未安装任何宿主功能插件。点击上方按钮即可按需导入。")
                            .font(.system(size: 12.5))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else {
                    ForEach(loader.records) { record in
                        pluginRow(record)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if record.source == .installed {
                                    Button(role: .destructive) {
                                        pendingDeletePlugin = record
                                    } label: {
                                        Label("卸载", systemImage: "trash")
                                    }
                                }
                            }
                    }
                }
            } header: {
                Text("已安装的 Gnoix 插件")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Gnoix 插件")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            loader.refreshDiscoveredRecords()
        }
        .alert(alertTitle, isPresented: $showingAlert) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
        .confirmationDialog(
            "确认卸载插件？",
            isPresented: Binding(
                get: { pendingDeletePlugin != nil },
                set: { if !$0 { pendingDeletePlugin = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = pendingDeletePlugin {
                Button("卸载「\(target.name)」", role: .destructive) {
                    uninstall(target)
                    pendingDeletePlugin = nil
                }
            }
            Button("取消", role: .cancel) {
                pendingDeletePlugin = nil
            }
        } message: {
            if let target = pendingDeletePlugin {
                Text("将从本地移除 \(target.name) (\(target.id))，重启应用后生效。")
            }
        }
    }

    @ViewBuilder
    private func pluginRow(_ record: GnoixPluginRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor(for: record))
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(record.name)
                            .font(.system(size: 15, weight: .semibold))
                        Text("v\(record.version)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundColor(.secondary)
                        Text(record.source.label)
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(record.source == .installed ? Color.blue.opacity(0.12) : Color.secondary.opacity(0.12))
                            .foregroundColor(record.source == .installed ? .blue : .secondary)
                            .clipShape(Capsule())
                    }

                    Text("ID: \(record.id) · API v\(record.apiVersion)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { record.isEnabled },
                    set: { loader.setPluginEnabled($0, id: record.id) }
                ))
                .labelsHidden()
            }

            if let details = record.details, !details.isEmpty {
                Text(details)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }

            Text(statusDescription(for: record))
                .font(.system(size: 11.5))
                .foregroundColor(statusColor(for: record))
                .lineLimit(3)
        }
        .padding(.vertical, 4)
    }

    /// 禁用态不能沿用 outcome 的“已加载”描述，否则开关与文案自相矛盾
    private func statusDescription(for record: GnoixPluginRecord) -> String {
        guard !record.isEnabled else { return record.outcome.description }
        return record.outcome.isLoaded ? "⏸ 已禁用 · 重启 Gnoix 后卸载" : "⏸ 已禁用 · 重启 Gnoix 后仍不加载"
    }

    private func statusColor(for record: GnoixPluginRecord) -> Color {
        if !record.isEnabled { return .secondary }
        switch record.outcome {
        case .loaded: return .green
        case .skipped: return .orange
        case .failed: return .red
        }
    }

    private func pickAndInstallPlugin() {
        let types: [UTType] = [.zip, .archive, .folder, .item]
        DocumentPickerHelper.pickDocument(contentTypes: types) { url in
            isImporting = true
            Task { @MainActor in
                defer { isImporting = false }
                do {
                    let manifest = try loader.installPlugin(from: url)
                    alertTitle = "导入成功"
                    alertMessage = "已安装 Gnoix 插件「\(manifest.name)」(v\(manifest.version))。\n请彻底退出并重新打开 Gnoix 以加载该插件。"
                    showingAlert = true
                } catch {
                    alertTitle = "导入失败"
                    alertMessage = error.localizedDescription
                    showingAlert = true
                }
            }
        }
    }

    private func uninstall(_ record: GnoixPluginRecord) {
        do {
            try loader.uninstallPlugin(id: record.id)
        } catch {
            alertTitle = "卸载失败"
            alertMessage = error.localizedDescription
            showingAlert = true
        }
    }
}
