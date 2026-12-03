//
//  PluginManagementView.swift
//  Gnoix
//
//  Gnoix 插件管理界面：导入 .gnoixplugin / .zip / .framework、检查并自更新、启用/禁用与卸载。
//

import SwiftUI
import UniformTypeIdentifiers
import GnoixPluginKit

struct PluginManagementView: View {
    @ObservedObject private var loader = ModulePluginLoader.shared
    @ObservedObject private var updater = PluginUpdateService.shared
    @State private var alertTitle: String = "提示"
    @State private var alertMessage: String = ""
    @State private var showingAlert: Bool = false
    @State private var isImporting: Bool = false
    @State private var isUpdatingAll: Bool = false
    @State private var pendingDeletePlugin: GnoixPluginRecord?

    var body: some View {
        List {
            if updater.availableUpdateCount > 0 {
                Section {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [Color.blue, Color.cyan],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .frame(width: 36, height: 36)
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(.white)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("发现 \(updater.availableUpdateCount) 个插件可更新")
                                .font(.system(size: 14.5, weight: .semibold))
                            Text("校验通过后将自动同源重签并覆盖安装")
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button {
                            updateAllPlugins()
                        } label: {
                            if isUpdatingAll {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text("全部更新")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isUpdatingAll)
                    }
                    .padding(.vertical, 3)
                }
            }

            if loader.needsRestartToApplyChanges {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.system(size: 20))
                            .foregroundColor(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("插件变更已保存")
                                .font(.system(size: 14, weight: .semibold))
                            Text("彻底退出并重新打开 Gnoix 后生效")
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Section {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color.blue.opacity(0.9), Color.indigo.opacity(0.85)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 42, height: 42)
                        Image(systemName: "puzzlepiece.extension.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("已启用 \(loader.enabledLoadedCount) / \(loader.records.count) 个插件")
                            .font(.system(size: 15.5, weight: .semibold))
                        Text("宿主运行时插件 · API v\(ModulePluginLoader.apiVersion)")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 3)

                Button {
                    pickAndInstallPlugin()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 19))
                            .foregroundColor(.blue)
                        Text(isImporting ? "正在导入插件..." : "导入插件 (.gnoixplugin / .zip)")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.primary)
                        Spacer()
                        if isImporting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                    }
                }
                .disabled(isImporting)
            } footer: {
                Text("Gnoix 插件用于扩展宿主自身，导入或更新后需重启生效。沙盒应用注入的 .dylib / .deb 请在「容器/自签 → 沙盒设置」中管理。")
                    .font(.system(size: 11.5))
            }

            Section {
                if loader.records.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "shippingbox")
                            .font(.system(size: 32))
                            .foregroundColor(.secondary.opacity(0.65))
                        Text("尚未安装 Gnoix 插件")
                            .font(.system(size: 15, weight: .semibold))
                        Text("宿主保持纯净微内核运行，点击上方即可按需导入。")
                            .font(.system(size: 12.5))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 26)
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
                Text("已安装插件")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Gnoix 插件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task {
                        await updater.checkAllInstalledPlugins(force: true)
                    }
                } label: {
                    if updater.isChecking {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 15, weight: .medium))
                    }
                }
                .accessibilityLabel("检查插件更新")
                .disabled(updater.isChecking || isUpdatingAll)
            }
        }
        .onAppear {
            loader.refreshDiscoveredRecords()
        }
        .task {
            await updater.checkAllInstalledPlugins(force: false)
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

    // MARK: - 插件行（精简 2 行高颜值卡片）

    @ViewBuilder
    private func pluginRow(_ record: GnoixPluginRecord) -> some View {
        let candidate = updater.updateCandidate(for: record.id)
        let state = updater.installState(for: record.id)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                pluginIconBadge(for: record)

                // 核心 2 行信息：第 1 行「名称 + 版本胶囊」，第 2 行「简洁副标题 / 异常状态」
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(record.name)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(record.isEnabled ? .primary : .secondary)
                            .lineLimit(1)

                        if let candidate {
                            Text("v\(record.version) → v\(candidate.latestVersion)")
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(candidate.isAPICompatible ? Color.green.opacity(0.14) : Color.orange.opacity(0.14))
                                .foregroundColor(candidate.isAPICompatible ? .green : .orange)
                                .clipShape(Capsule())
                        } else {
                            Text("v\(record.version)")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color(UIColor.tertiarySystemFill))
                                .foregroundColor(.secondary)
                                .clipShape(Capsule())
                        }
                    }

                    Text(compactSubtitle(for: record, state: state))
                        .font(.system(size: 12))
                        .foregroundColor(compactSubtitleColor(for: record, state: state))
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if let candidate {
                    updateActionControl(pluginID: record.id, candidate: candidate, state: state)
                }

                Toggle("", isOn: Binding(
                    get: { record.isEnabled },
                    set: { loader.setPluginEnabled($0, id: record.id) }
                ))
                .labelsHidden()
            }

            if let candidate, let changelog = candidate.changelog, !changelog.isEmpty {
                Text(changelog)
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .padding(.leading, 50)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func pluginIconBadge(for record: GnoixPluginRecord) -> some View {
        let style = pluginVisualStyle(for: record.id)
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: record.isEnabled ? style.colors : [Color.gray.opacity(0.35), Color.gray.opacity(0.25)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 38, height: 38)
                .overlay(
                    Image(systemName: style.symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                )

            Circle()
                .fill(statusColor(for: record))
                .frame(width: 10, height: 10)
                .overlay(
                    Circle()
                        .stroke(Color(UIColor.secondarySystemGroupedBackground), lineWidth: 1.8)
                )
                .offset(x: 2, y: 2)
        }
    }

    private func pluginVisualStyle(for id: String) -> (symbol: String, colors: [Color]) {
        switch id.lowercased() {
        case "video":
            return ("play.tv.fill", [.blue, .cyan])
        case "novel", "bookshelf":
            return ("book.fill", [.orange, .pink])
        case "music":
            return ("music.note", [.pink, .purple])
        case "reloc", "location":
            return ("location.fill", [.green, .teal])
        case "hongguo":
            return ("film.stack.fill", [.red, .orange])
        default:
            return ("puzzlepiece.extension.fill", [.indigo, .blue])
        }
    }

    /// 紧凑第 2 行副标题：仅呈现关键元信息或异常/更新态，彻底告别多余的底部状态行
    private func compactSubtitle(for record: GnoixPluginRecord, state: PluginUpdateInstallState) -> String {
        switch state {
        case .completed(let ver):
            return "已更新至 v\(ver) · 重启生效"
        case .failed(let msg):
            return "更新失败：\(msg)"
        default:
            break
        }

        if !record.isEnabled {
            return "\(record.id) · 已禁用（重启生效）"
        }
        switch record.outcome {
        case .loaded:
            return "\(record.id) · API v\(record.apiVersion)"
        case .skipped(let reason):
            return "\(record.id) · \(reason)"
        case .failed(let reason):
            return "加载失败：\(reason)"
        }
    }

    private func compactSubtitleColor(for record: GnoixPluginRecord, state: PluginUpdateInstallState) -> Color {
        switch state {
        case .completed:
            return .green
        case .failed:
            return .red
        default:
            break
        }
        if !record.isEnabled { return .secondary }
        switch record.outcome {
        case .loaded: return .secondary
        case .skipped: return .orange
        case .failed: return .red
        }
    }

    private func statusColor(for record: GnoixPluginRecord) -> Color {
        if !record.isEnabled { return .gray }
        switch record.outcome {
        case .loaded: return .green
        case .skipped: return .orange
        case .failed: return .red
        }
    }

    @ViewBuilder
    private func updateActionControl(
        pluginID: String,
        candidate: PluginUpdateCandidate,
        state: PluginUpdateInstallState
    ) -> some View {
        switch state {
        case .downloading(let progress):
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("\(Int(progress * 100))%")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.blue)
            }
        case .verifying, .installing:
            ProgressView()
                .controlSize(.mini)
        default:
            Button {
                updateSinglePlugin(id: pluginID)
            } label: {
                Text("更新")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
            .disabled(!candidate.isAPICompatible || isUpdatingAll)
        }
    }

    private func updateSinglePlugin(id: String) {
        Task { @MainActor in
            do {
                let manifest = try await updater.installUpdate(for: id)
                alertTitle = "插件更新完成"
                alertMessage = "「\(manifest.name)」已更新至 v\(manifest.version) 并完成同源重签。\n请彻底退出并重新打开 Gnoix 生效。"
                showingAlert = true
            } catch {
                alertTitle = "插件更新失败"
                alertMessage = error.localizedDescription
                showingAlert = true
            }
        }
    }

    private func updateAllPlugins() {
        isUpdatingAll = true
        Task { @MainActor in
            defer { isUpdatingAll = false }
            let result = await updater.installAllAvailableUpdates()
            alertTitle = result.failed == 0 ? "全部插件已更新" : "部分插件更新完成"
            alertMessage = "成功更新 \(result.succeeded) 个插件" + (result.failed > 0 ? "，失败 \(result.failed) 个。" : "。\n请彻底退出并重新打开 Gnoix 生效。")
            showingAlert = true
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
