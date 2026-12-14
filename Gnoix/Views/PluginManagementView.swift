//
//  PluginManagementView.swift
//  Gnoix
//
//  Gnoix 插件管理界面：双列卡片面板、点击弹出插件详情与设置、导入 .gnoixplugin / .zip、检查并自更新、启停与卸载。
//

import SwiftUI
import UniformTypeIdentifiers
import GnoixPluginKit

private struct SelectedPluginSheetItem: Identifiable {
    let id: String
}

struct PluginManagementView: View {
    @ObservedObject private var loader = ModulePluginLoader.shared
    @ObservedObject private var updater = PluginUpdateService.shared
    @State private var selectedPluginForSheet: SelectedPluginSheetItem?
    @State private var pendingDeletePlugin: GnoixPluginRecord?
    @State private var alertTitle: String = "提示"
    @State private var alertMessage: String = ""
    @State private var showingAlert: Bool = false
    @State private var isImporting: Bool = false
    @State private var isUpdatingAll: Bool = false

    private let gridColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 16) {
                overviewHeaderCard

                if updater.availableUpdateCount > 0 {
                    updateAvailableBanner
                }

                if loader.needsRestartToApplyChanges {
                    restartRequiredBanner
                }

                pluginsGridSection

                Text("Gnoix 插件用于扩展宿主自身能力，启停、更新或卸载后需重启生效。沙盒应用注入的 .dylib / .deb 请在「容器 → 设置」中管理。")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Gnoix 插件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    pickAndInstallPlugin()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                }
                .accessibilityLabel("导入插件")
                .disabled(isImporting)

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
                            .font(.system(size: 14.5, weight: .medium))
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
        .sheet(item: $selectedPluginForSheet) { item in
            PluginDetailSheetView(
                pluginID: item.id,
                isUpdatingAll: isUpdatingAll,
                onUpdateSingle: { id in updateSinglePlugin(id: id) },
                onUninstall: { record in uninstall(record) }
            )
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

    // MARK: - 顶部概览与快捷操作卡片

    private var overviewHeaderCard: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.blue, Color.indigo],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 44, height: 44)
                    Image(systemName: "puzzlepiece.extension.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(.white)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("已启用 \(loader.enabledLoadedCount) / \(loader.records.count) 个插件")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.primary)
                    Text("轻点任意插件卡片管理启停与专属设置 · API v\(ModulePluginLoader.apiVersion)")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 0)
            }

            HStack(spacing: 10) {
                Button {
                    pickAndInstallPlugin()
                } label: {
                    HStack(spacing: 6) {
                        if isImporting {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        Text(isImporting ? "正在导入..." : "导入插件")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(Color.accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isImporting)

                Button {
                    Task {
                        await updater.checkAllInstalledPlugins(force: true)
                    }
                } label: {
                    HStack(spacing: 6) {
                        if updater.isChecking {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 13.5, weight: .semibold))
                        }
                        Text(updater.isChecking ? "检查中..." : "检查更新")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(Color(UIColor.tertiarySystemFill))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(updater.isChecking || isUpdatingAll)
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.05), lineWidth: 0.5)
        )
    }

    // MARK: - 条件横幅

    private var updateAvailableBanner: some View {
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
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("发现 \(updater.availableUpdateCount) 个插件可更新")
                    .font(.system(size: 14, weight: .semibold))
                Text("校验通过后自动同源重签并覆盖安装")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
            }

            Spacer(minLength: 6)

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
        .padding(13)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(Color.blue.opacity(0.22), lineWidth: 0.8)
        )
    }

    private var restartRequiredBanner: some View {
        HStack(spacing: 11) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.system(size: 20))
                .foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("插件变更已保存")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.primary)
                Text("彻底退出并重新打开 Gnoix 后生效")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Color.orange.opacity(0.11))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.orange.opacity(0.24), lineWidth: 0.7)
        )
    }

    // MARK: - 双列插件卡片网格

    @ViewBuilder
    private var pluginsGridSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("已安装插件")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                if !loader.records.isEmpty {
                    Text("轻点配置 · 长按快捷操作")
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                }
            }
            .padding(.horizontal, 4)

            if loader.records.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "shippingbox")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary.opacity(0.6))
                    Text("尚未安装 Gnoix 插件")
                        .font(.system(size: 15, weight: .semibold))
                    Text("宿主保持纯净微内核运行，支持导入 .gnoixplugin 或 .zip 插件包。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .padding(.horizontal, 16)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                LazyVGrid(columns: gridColumns, spacing: 12) {
                    ForEach(loader.records) { record in
                        pluginGridCard(record)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func pluginGridCard(_ record: GnoixPluginRecord) -> some View {
        let candidate = updater.updateCandidate(for: record.id)
        let state = updater.installState(for: record.id)
        let settingsCount = ModuleSettingsRegistry.shared.entries(for: record.id).count
        let badge = cardStatusBadge(for: record, candidate: candidate, state: state)

        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            selectedPluginForSheet = SelectedPluginSheetItem(id: record.id)
        } label: {
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .top) {
                    PluginIconBadge(
                        record: record,
                        size: 44,
                        cornerRadius: 12,
                        iconFontSize: 18,
                        dotSize: 10
                    )
                    Spacer(minLength: 4)
                    Text(badge.text)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(badge.color)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(badge.color.opacity(0.13))
                        .clipShape(Capsule())
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(record.name)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundColor(record.isEnabled ? .primary : .secondary)
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        Text(candidate != nil ? "v\(record.version) → v\(candidate!.latestVersion)" : "v\(record.version)")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(candidate != nil ? .green : .secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((candidate != nil ? Color.green.opacity(0.12) : Color(UIColor.tertiarySystemFill)))
                            .clipShape(Capsule())
                            .lineLimit(1)
                    }

                    Text(PluginVisualMeta.compactSubtitle(for: record, state: state))
                        .font(.system(size: 11))
                        .foregroundColor(PluginVisualMeta.compactSubtitleColor(for: record, state: state))
                        .lineLimit(1)
                }

                HStack(spacing: 5) {
                    if settingsCount > 0 {
                        HStack(spacing: 3.5) {
                            Image(systemName: "gearshape.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("\(settingsCount) 项设置")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.11))
                        .clipShape(Capsule())
                    } else {
                        Text(record.source.label)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color(UIColor.tertiarySystemFill))
                            .clipShape(Capsule())
                    }

                    Spacer(minLength: 0)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                }
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(
                        candidate != nil ? Color.green.opacity(0.32) : Color.primary.opacity(0.05),
                        lineWidth: candidate != nil ? 1.0 : 0.5
                    )
            )
            .opacity(record.isEnabled ? 1.0 : 0.82)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                selectedPluginForSheet = SelectedPluginSheetItem(id: record.id)
            } label: {
                Label("插件详情与设置", systemImage: "slider.horizontal.3")
            }

            Button {
                loader.setPluginEnabled(!record.isEnabled, id: record.id)
            } label: {
                Label(record.isEnabled ? "禁用插件" : "启用插件", systemImage: record.isEnabled ? "pause.circle" : "play.circle")
            }

            if let candidate, candidate.isAPICompatible {
                Button {
                    updateSinglePlugin(id: record.id)
                } label: {
                    Label("更新到 v\(candidate.latestVersion)", systemImage: "arrow.down.circle")
                }
                .disabled(isUpdatingAll)
            }

            if record.source == .installed {
                Divider()
                Button(role: .destructive) {
                    pendingDeletePlugin = record
                } label: {
                    Label("卸载插件", systemImage: "trash")
                }
            }
        }
    }

    private func cardStatusBadge(
        for record: GnoixPluginRecord,
        candidate: PluginUpdateCandidate?,
        state: PluginUpdateInstallState
    ) -> (text: String, color: Color) {
        switch state {
        case .downloading(let progress):
            return ("\(Int(progress * 100))%", .blue)
        case .verifying, .installing:
            return ("更新中", .blue)
        case .completed:
            return ("待重启", .green)
        case .failed:
            return ("更新失败", .red)
        case .idle:
            break
        }
        if let candidate {
            return (candidate.isAPICompatible ? "可更新" : "API不兼容", candidate.isAPICompatible ? .green : .orange)
        }
        if !record.isEnabled {
            return ("已禁用", .gray)
        }
        switch record.outcome {
        case .loaded:
            return ("已启用", .green)
        case .skipped:
            return ("已跳过", .orange)
        case .failed:
            return ("异常", .red)
        @unknown default:
            return ("未知", .gray)
        }
    }

    // MARK: - 业务动作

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

// MARK: - 点击插件弹出的详情、设置与管理 Sheet

private struct PluginDetailSheetView: View {
    let pluginID: String
    let isUpdatingAll: Bool
    let onUpdateSingle: (String) -> Void
    let onUninstall: (GnoixPluginRecord) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var loader = ModulePluginLoader.shared
    @ObservedObject private var updater = PluginUpdateService.shared
    @State private var showingUninstallConfirm = false

    private var record: GnoixPluginRecord? {
        loader.records.first(where: { $0.id == pluginID })
    }

    var body: some View {
        NavigationStack {
            Group {
                if let record {
                    detailList(for: record)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 32))
                            .foregroundColor(.secondary)
                        Text("插件已移除")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(UIColor.systemGroupedBackground))
                }
            }
            .navigationTitle(record?.name ?? "插件详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
        }
    }

    @ViewBuilder
    private func detailList(for record: GnoixPluginRecord) -> some View {
        let entries = ModuleSettingsRegistry.shared.entries(for: record.id)
        let candidate = updater.updateCandidate(for: record.id)
        let state = updater.installState(for: record.id)

        List {
            // 1. 插件信息头部
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 14) {
                        PluginIconBadge(
                            record: record,
                            size: 54,
                            cornerRadius: 14,
                            iconFontSize: 22,
                            dotSize: 12
                        )

                        VStack(alignment: .leading, spacing: 5) {
                            Text(record.name)
                                .font(.system(size: 18, weight: .bold))
                                .foregroundColor(.primary)

                            HStack(spacing: 6) {
                                Text("v\(record.version)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(Color(UIColor.tertiarySystemFill))
                                    .clipShape(Capsule())

                                Text(record.source.label)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(Color(UIColor.tertiarySystemFill))
                                    .clipShape(Capsule())

                                Text("API v\(record.apiVersion)")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }

                            Text(PluginVisualMeta.compactSubtitle(for: record, state: state))
                                .font(.system(size: 12))
                                .foregroundColor(PluginVisualMeta.compactSubtitleColor(for: record, state: state))
                        }

                        Spacer(minLength: 0)
                    }

                    if let details = record.details, !details.isEmpty {
                        Text(details)
                            .font(.system(size: 12.5))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let author = record.author, !author.isEmpty {
                        HStack(spacing: 4) {
                            Text("作者")
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                            Text(author)
                                .foregroundColor(.secondary)
                        }
                        .font(.system(size: 11.5))
                    }
                }
                .padding(.vertical, 4)
            }

            // 2. 插件专属设置（仅该插件有注册设置项时展示）
            if !entries.isEmpty {
                Section {
                    ForEach(entries) { entry in
                        NavigationLink {
                            entry.destination()
                        } label: {
                            HStack(spacing: 12) {
                                SettingsIconBadge(
                                    icon: entry.iconSystemName,
                                    background: entry.tintColor
                                )
                                Text(entry.title)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(.primary)
                                Spacer()
                                if let count = entry.badgeCount?(), count > 0 {
                                    Text("\(count)")
                                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                                        .foregroundColor(.secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(Color(UIColor.tertiarySystemFill))
                                        .clipShape(Capsule())
                                }
                            }
                        }
                    }
                } header: {
                    Text("插件设置")
                } footer: {
                    if !record.isEnabled {
                        Text("当前插件已设为停用，重启 Gnoix 后以上设置入口将随插件一同停用。")
                            .font(.system(size: 11.5))
                    }
                }
            }

            // 3. 可用更新
            if let candidate {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("发现新版本 v\(candidate.latestVersion)")
                                    .font(.system(size: 15, weight: .semibold))
                                Text("当前版本 v\(record.version)")
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            updateActionControl(pluginID: record.id, candidate: candidate, state: state)
                        }

                        if let changelog = candidate.changelog, !changelog.isEmpty {
                            Text(changelog)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 3)
                } header: {
                    Text("版本更新")
                }
            }

            // 4. 插件启停与卸载管理
            Section {
                Toggle(isOn: Binding(
                    get: { record.isEnabled },
                    set: { loader.setPluginEnabled($0, id: record.id) }
                )) {
                    HStack(spacing: 12) {
                        SettingsIconBadge(
                            icon: record.isEnabled ? "power.circle.fill" : "pause.circle.fill",
                            background: record.isEnabled ? .green : .gray
                        )
                        Text("启用插件")
                            .font(.system(size: 15, weight: .medium))
                    }
                }

                if record.source == .installed {
                    Button(role: .destructive) {
                        showingUninstallConfirm = true
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(icon: "trash.fill", background: .red)
                            Text("卸载插件")
                                .font(.system(size: 15, weight: .medium))
                        }
                    }
                }
            } header: {
                Text("插件管理")
            } footer: {
                Text("启停、更新或卸载后，需彻底退出并重新打开 Gnoix 生效。")
                    .font(.system(size: 11.5))
            }
        }
        .listStyle(.insetGrouped)
        .confirmationDialog(
            "确认卸载「\(record.name)」？",
            isPresented: $showingUninstallConfirm,
            titleVisibility: .visible
        ) {
            Button("卸载「\(record.name)」", role: .destructive) {
                onUninstall(record)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将从本地移除 \(record.name) (\(record.id))，重启应用后生效。")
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
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.small)
                Text("\(Int(progress * 100))%")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(.blue)
            }
        case .verifying, .installing:
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.small)
                Text("安装中")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
            }
        default:
            Button {
                onUpdateSingle(pluginID)
            } label: {
                Text(candidate.isAPICompatible ? "立即更新" : "API 不兼容")
                    .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!candidate.isAPICompatible || isUpdatingAll)
        }
    }
}

// MARK: - 共享插件视觉元信息与图标组件

private enum PluginVisualMeta {
    static func style(for id: String) -> (symbol: String, colors: [Color]) {
        switch id.lowercased() {
        case "video":
            return ("play.tv.fill", [.blue, .cyan])
        case "yingmu":
            return ("sparkles.tv.fill", [.orange, .red])
        case "novel", "bookshelf":
            return ("book.fill", [.orange, .pink])
        case "music":
            return ("music.note", [.pink, .purple])
        case "reloc", "location":
            return ("location.fill", [.green, .teal])
        case "hongguo":
            return ("film.stack.fill", [.red, .orange])
        case "appstore":
            return ("arrow.down.app.fill", [.blue, .indigo])
        default:
            return ("puzzlepiece.extension.fill", [.indigo, .blue])
        }
    }

    static func statusColor(for record: GnoixPluginRecord) -> Color {
        if !record.isEnabled { return .gray }
        switch record.outcome {
        case .loaded: return .green
        case .skipped: return .orange
        case .failed: return .red
        @unknown default: return .gray
        }
    }

    static func compactSubtitle(for record: GnoixPluginRecord, state: PluginUpdateInstallState) -> String {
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
            return "\(record.id) · 已加载"
        case .skipped(let reason):
            return "\(record.id) · \(reason)"
        case .failed(let reason):
            return "加载失败：\(reason)"
        }
    }

    static func compactSubtitleColor(for record: GnoixPluginRecord, state: PluginUpdateInstallState) -> Color {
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
        @unknown default: return .gray
        }
    }
}

private struct PluginIconBadge: View {
    let record: GnoixPluginRecord
    let size: CGFloat
    let cornerRadius: CGFloat
    let iconFontSize: CGFloat
    let dotSize: CGFloat

    var body: some View {
        let style = PluginVisualMeta.style(for: record.id)
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: record.isEnabled ? style.colors : [Color.gray.opacity(0.35), Color.gray.opacity(0.25)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: size, height: size)
                .overlay(
                    Image(systemName: style.symbol)
                        .font(.system(size: iconFontSize, weight: .semibold))
                        .foregroundColor(.white)
                )

            Circle()
                .fill(PluginVisualMeta.statusColor(for: record))
                .frame(width: dotSize, height: dotSize)
                .overlay(
                    Circle()
                        .stroke(Color(UIColor.secondarySystemGroupedBackground), lineWidth: 1.8)
                )
                .offset(x: 2, y: 2)
        }
    }
}
