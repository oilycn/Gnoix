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
    @State private var isEmbeddingPlugins: Bool = false
    @State private var embedStatusText: String = ""
    @State private var didTriggerEmbedOTA: Bool = false

    private let gridColumns = [
        GridItem(.adaptive(minimum: 158, maximum: 220), spacing: 12)
    ]

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 16) {
                overviewHeaderCard

                if updater.availableUpdateCount > 0 {
                    updateAvailableBanner
                }

                if loader.requiresBundleEmbedToLoadPlugins && (loader.hasPendingBundleEmbedChanges || didTriggerEmbedOTA) {
                    adHocEmbedBanner
                } else if loader.needsRestartToApplyChanges {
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
            .frame(maxWidth: 860)
            .frame(maxWidth: .infinity)
        }
        .gnoixAmbientBackground(tint: .indigo)
        .gnoixSoftTopScrollEdge()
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
                GnoixSoftIconBadge(
                    icon: "puzzlepiece.extension.fill",
                    colors: [.blue, .indigo],
                    size: 40,
                    iconSize: 18,
                    cornerRadius: 11
                )

                VStack(alignment: .leading, spacing: 2.5) {
                    Text("插件工作台")
                        .font(.system(size: 16.5, weight: .bold, design: .rounded))
                        .foregroundColor(.primary)
                    Text("轻点卡片管理设置 · 长按快捷操作")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Text("API v\(ModulePluginLoader.apiVersion)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(.indigo)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(Color.indigo.opacity(0.12), in: Capsule())
            }

            HStack(spacing: 0) {
                overviewMetricColumn(
                    value: "\(loader.enabledLoadedCount)",
                    label: "已启用",
                    color: .green
                )

                Rectangle()
                    .fill(GnoixDS.cardBorder)
                    .frame(width: 0.6, height: 26)

                overviewMetricColumn(
                    value: "\(loader.records.count)",
                    label: "已安装",
                    color: .primary
                )

                Rectangle()
                    .fill(GnoixDS.cardBorder)
                    .frame(width: 0.6, height: 26)

                overviewMetricColumn(
                    value: "\(updater.availableUpdateCount)",
                    label: "可更新",
                    color: updater.availableUpdateCount > 0 ? .blue : .secondary
                )
            }
            .padding(.vertical, 8)
            .background(GnoixDS.elevatedFill, in: RoundedRectangle(cornerRadius: GnoixDS.controlRadius, style: .continuous))
        }
        .padding(14)
        .gnoixCard(radius: GnoixDS.heroRadius, tintWash: .indigo)
    }

    @ViewBuilder
    private func overviewMetricColumn(value: String, label: String, color: Color) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .foregroundColor(color)
                .monospacedDigit()
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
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
        .gnoixCard(radius: GnoixDS.cardRadius, accentBorder: Color.blue.opacity(0.32), tintWash: .blue)
    }

    private var adHocEmbedBanner: some View {
        let summary = loader.pendingBundleEmbedSummary()
        let pendingTotal = summary.toAddOrUpdate.count + summary.toRemove.count
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 11) {
                GnoixSoftIconBadge(
                    icon: "shippingbox.and.arrow.backward.fill",
                    colors: [.orange, .pink],
                    size: 38,
                    iconSize: 16,
                    cornerRadius: 11
                )

                VStack(alignment: .leading, spacing: 2.5) {
                    Text(pendingTotal > 0 ? "有 \(pendingTotal) 项插件待内嵌至安装包" : "内嵌重签包已就绪")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.primary)
                    Text("分发证书宿主无 get-task-allow，需将插件写入 App 包并用同源 P12 重签覆盖安装后生效")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !summary.toAddOrUpdate.isEmpty || !summary.toRemove.isEmpty {
                let addNames = summary.toAddOrUpdate.map { "\($0.name) v\($0.version)" }.joined(separator: "、")
                let removeNames = summary.toRemove.map { $0.name }.joined(separator: "、")
                VStack(alignment: .leading, spacing: 3) {
                    if !addNames.isEmpty {
                        Text("待内嵌/更新：\(addNames)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(.orange)
                    }
                    if !removeNames.isEmpty {
                        Text("待移除：\(removeNames)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(.red)
                    }
                }
            }

            if isEmbeddingPlugins && !embedStatusText.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(embedStatusText)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }

            HStack(spacing: 10) {
                Button {
                    triggerEmbedAndOTAResign()
                } label: {
                    HStack(spacing: 6) {
                        if isEmbeddingPlugins {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                            Text("正在打包重签...")
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            Text("内嵌插件并重签安装")
                        }
                    }
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9.5)
                    .background(
                        LinearGradient(colors: [.orange, .pink], startPoint: .leading, endPoint: .trailing)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(GnoixPressButtonStyle())
                .disabled(isEmbeddingPlugins)
            }

            if didTriggerEmbedOTA {
                Button {
                    OTAInstallerService.shared.openSafariInstallPage()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "safari.fill")
                            .font(.system(size: 12))
                        Text("若未弹出安装确认，点击在 Safari 中打开安装页")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundColor(.accentColor)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 2)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(13)
        .gnoixCard(radius: GnoixDS.cardRadius, accentBorder: Color.orange.opacity(0.35), tintWash: .orange)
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
                VStack(spacing: 12) {
                    Image(systemName: "shippingbox")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary.opacity(0.6))
                    Text("尚未安装 Gnoix 插件")
                        .font(.system(size: 15, weight: .semibold))
                    Text("宿主保持纯净微内核运行，支持导入 .gnoixplugin 或 .zip 插件包。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Button {
                        pickAndInstallPlugin()
                    } label: {
                        Label(isImporting ? "正在导入..." : "导入插件", systemImage: "plus.circle.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(Color.accentColor)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isImporting)
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .padding(.horizontal, 16)
                .gnoixCard(radius: GnoixDS.cardRadius)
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
            .gnoixCard(
                radius: GnoixDS.cardRadius,
                accentBorder: candidate != nil ? Color.green.opacity(0.45) : nil,
                tintWash: record.isEnabled ? PluginVisualMeta.style(for: record.id).colors.first : nil
            )
            .opacity(record.isEnabled ? 1.0 : 0.82)
        }
        .buttonStyle(GnoixPressButtonStyle())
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
            } else if record.source == .embedded && loader.requiresBundleEmbedToLoadPlugins {
                let isMarkedRemove = loader.pendingRemoveEmbeddedPluginIDs.contains(record.id)
                Divider()
                Button(role: isMarkedRemove ? nil : .destructive) {
                    loader.togglePendingRemoveEmbeddedPlugin(id: record.id)
                } label: {
                    Label(
                        isMarkedRemove ? "取消卸载标记" : "标记卸载（重签后移除）",
                        systemImage: isMarkedRemove ? "arrow.uturn.backward" : "trash"
                    )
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
        if loader.pendingRemoveEmbeddedPluginIDs.contains(record.id) {
            return ("待移除", .orange)
        }
        if record.source == .installed && loader.requiresBundleEmbedToLoadPlugins {
            return ("待内嵌", .orange)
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

    private func triggerEmbedAndOTAResign() {
        guard !isEmbeddingPlugins else { return }
        isEmbeddingPlugins = true
        embedStatusText = "正在打包 Gnoix 并嵌入插件..."
        Task { @MainActor in
            defer { isEmbeddingPlugins = false }
            let result = await AutoSignManager.shared.embedPluginsIntoHostAndInstallViaOTA { step, _ in
                embedStatusText = step
            }
            if result.success {
                didTriggerEmbedOTA = true
                embedStatusText = "请在系统弹窗中点击「安装」覆盖当前应用。"
            } else {
                alertTitle = "内嵌重签失败"
                alertMessage = result.message
                showingAlert = true
            }
        }
    }

    private func updateSinglePlugin(id: String) {
        Task { @MainActor in
            do {
                let manifest = try await updater.installUpdate(for: id)
                alertTitle = "插件更新完成"
                alertMessage = loader.requiresBundleEmbedToLoadPlugins
                    ? "「\(manifest.name)」v\(manifest.version) 已下载暂存。\n请点击本页顶部的「内嵌插件并重签安装」覆盖当前 Gnoix 后生效。"
                    : "「\(manifest.name)」已更新至 v\(manifest.version) 并完成同源重签。\n请彻底退出并重新打开 Gnoix 生效。"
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
            let tail = loader.requiresBundleEmbedToLoadPlugins
                ? "。\n请点击本页顶部的「内嵌插件并重签安装」覆盖当前 Gnoix 后生效。"
                : "。\n请彻底退出并重新打开 Gnoix 生效。"
            alertMessage = "成功更新 \(result.succeeded) 个插件" + (result.failed > 0 ? "，失败 \(result.failed) 个。" : tail)
            showingAlert = true
        }
    }

    private func pickAndInstallPlugin() {
        var types: [UTType] = []
        if let exportedPluginType = UTType("cn.oily.gnoix.plugin") {
            types.append(exportedPluginType)
        }
        if let gnoixExtType = UTType(filenameExtension: "gnoixplugin"),
           !types.contains(gnoixExtType) {
            types.append(gnoixExtType)
        }
        types.append(.zip)
        DocumentPickerHelper.pickDocument(contentTypes: types, asCopy: true) { url in
            isImporting = true
            Task { @MainActor in
                defer { isImporting = false }
                let stageSubdir = "PluginImportPicker-\(UUID().uuidString)"
                defer {
                    try? FileManager.default.removeItem(
                        at: FileManager.default.temporaryDirectory.appendingPathComponent(stageSubdir, isDirectory: true)
                    )
                }
                do {
                    var targetURL = url
                    var isDir: ObjCBool = false
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if !(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue) {
                        targetURL = try DocumentPickerHelper.stageFileToSandboxSafely(from: url, subdirectory: stageSubdir)
                    }
                    let manifest = try loader.installPlugin(from: targetURL)
                    alertTitle = "导入成功"
                    var msg = loader.requiresBundleEmbedToLoadPlugins
                        ? "已暂存 Gnoix 插件「\(manifest.name)」(v\(manifest.version))。\n由于当前为分发证书（无 get-task-allow），请点击插件页顶部的「内嵌插件并重签安装」将插件写入安装包并覆盖安装后加载。"
                        : "已安装 Gnoix 插件「\(manifest.name)」(v\(manifest.version))。\n请彻底退出并重新打开 Gnoix 以加载该插件。"
                    if let notice = loader.lastInstallResignNotice, !notice.isEmpty && !loader.requiresBundleEmbedToLoadPlugins {
                        msg += "\n\n" + notice
                    }
                    alertMessage = msg
                    // 等待系统 UIDocumentPickerViewController 完成退场动画，避免被系统弹窗转场吞掉 .alert
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    showingAlert = true
                } catch {
                    alertTitle = "导入失败"
                    alertMessage = error.localizedDescription
                    try? await Task.sleep(nanoseconds: 350_000_000)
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
                } else if record.source == .embedded && loader.requiresBundleEmbedToLoadPlugins {
                    let isMarkedRemove = loader.pendingRemoveEmbeddedPluginIDs.contains(record.id)
                    Button(role: isMarkedRemove ? nil : .destructive) {
                        loader.togglePendingRemoveEmbeddedPlugin(id: record.id)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(
                                icon: isMarkedRemove ? "arrow.uturn.backward" : "trash.fill",
                                background: isMarkedRemove ? .orange : .red
                            )
                            Text(isMarkedRemove ? "取消卸载标记" : "标记卸载（重签后移除）")
                                .font(.system(size: 15, weight: .medium))
                        }
                    }
                }
            } header: {
                Text("插件管理")
            } footer: {
                Text(loader.requiresBundleEmbedToLoadPlugins
                     ? "当前为分发证书模式：增删或更新外部插件后，需在插件页点击「内嵌插件并重签安装」覆盖当前 Gnoix 后生效。"
                     : "启停、更新或卸载后，需彻底退出并重新打开 Gnoix 生效。")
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

@MainActor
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
        if ModulePluginLoader.shared.pendingRemoveEmbeddedPluginIDs.contains(record.id)
            || (record.source == .installed && ModulePluginLoader.shared.requiresBundleEmbedToLoadPlugins) {
            return .orange
        }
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

        if ModulePluginLoader.shared.pendingRemoveEmbeddedPluginIDs.contains(record.id) {
            return "\(record.id) · 待重签后移除"
        }
        if record.source == .installed && ModulePluginLoader.shared.requiresBundleEmbedToLoadPlugins {
            return "\(record.id) · 待内嵌重签生效"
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
        if ModulePluginLoader.shared.pendingRemoveEmbeddedPluginIDs.contains(record.id)
            || (record.source == .installed && ModulePluginLoader.shared.requiresBundleEmbedToLoadPlugins) {
            return .orange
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
