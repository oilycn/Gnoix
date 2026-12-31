//
//  PluginManagementView.swift
//  Gnoix
//
//  Gnoix 插件管理与商店基础界面：
//  - 紧凑 App Store 风格单列行布局（替代原先的大双列卡片与冗长概览头）；
//  - 顶部「已安装 / 商店」分段切换，为后续官方插件商店模式预留完整架构；
//  - 支持导入本地 .gnoixplugin / .zip、自定义 HTTPS 插件源、SHA-256 校验下载安装、自更新、启停与卸载。
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers
import GnoixPluginKit

private struct SelectedPluginSheetItem: Identifiable {
    let id: String
}

private enum PluginPageTab: String, CaseIterable, Identifiable {
    case installed
    case store

    var id: String { rawValue }
}

struct PluginManagementView: View {
    @ObservedObject private var loader = ModulePluginLoader.shared
    @ObservedObject private var updater = PluginUpdateService.shared
    @ObservedObject private var store = PluginStoreService.shared

    @State private var activeTab: PluginPageTab = .installed
    @State private var storeSearchText: String = ""
    @State private var selectedCategory: PluginStoreCategory = .all
    @State private var selectedPluginForSheet: SelectedPluginSheetItem?
    @State private var selectedStoreItemForSheet: PluginStoreItem?
    @State private var showingSourcesSheet: Bool = false
    @State private var pendingDeletePlugin: GnoixPluginRecord?

    @State private var alertTitle: String = "提示"
    @State private var alertMessage: String = ""
    @State private var showingAlert: Bool = false
    @State private var isImporting: Bool = false
    @State private var isUpdatingAll: Bool = false
    @State private var isEmbeddingPlugins: Bool = false
    @State private var embedStatusText: String = ""
    @State private var didTriggerEmbedOTA: Bool = false

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 12) {
                topSegmentedPicker

                switch activeTab {
                case .installed:
                    installedTabContent
                case .store:
                    storeTabContent
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 28)
            .frame(maxWidth: 780)
            .frame(maxWidth: .infinity)
        }
        .refreshable {
            switch activeTab {
            case .installed:
                await updater.checkAllInstalledPlugins(force: true)
            case .store:
                await store.refreshCatalog(force: true)
            }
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
                .accessibilityLabel("导入本地插件")
                .disabled(isImporting)

                Button {
                    Task {
                        if activeTab == .installed {
                            await updater.checkAllInstalledPlugins(force: true)
                        } else {
                            await store.refreshCatalog(force: true)
                        }
                    }
                } label: {
                    let busy = (activeTab == .installed && updater.isChecking) || (activeTab == .store && store.isRefreshing)
                    if busy {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 14.5, weight: .medium))
                    }
                }
                .accessibilityLabel(activeTab == .installed ? "检查插件更新" : "刷新插件商店")
                .disabled(updater.isChecking || store.isRefreshing || isUpdatingAll)
            }
        }
        .onAppear {
            loader.refreshDiscoveredRecords()
        }
        .task {
            await updater.checkAllInstalledPlugins(force: false)
        }
        .onChange(of: activeTab) { newTab in
            if newTab == .store {
                Task {
                    await store.refreshCatalog(force: false)
                }
            }
        }
        .sheet(item: $selectedPluginForSheet) { item in
            PluginDetailSheetView(
                pluginID: item.id,
                isUpdatingAll: isUpdatingAll,
                onUpdateSingle: { id in updateSinglePlugin(id: id) },
                onUninstall: { record in uninstall(record) }
            )
        }
        .sheet(item: $selectedStoreItemForSheet) { item in
            PluginStoreDetailSheet(
                item: item,
                onInstall: { storeItem in installStoreItem(storeItem) },
                onOpenInstalled: { pluginID in
                    selectedStoreItemForSheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        selectedPluginForSheet = SelectedPluginSheetItem(id: pluginID)
                    }
                }
            )
        }
        .sheet(isPresented: $showingSourcesSheet) {
            PluginStoreSourcesSheet()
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

    // MARK: - 顶部「已安装 / 商店」分段切换

    private var topSegmentedPicker: some View {
        Picker("", selection: $activeTab) {
            Text(loader.records.isEmpty ? "已安装" : "已安装 (\(loader.records.count))")
                .tag(PluginPageTab.installed)
            Text(store.items.isEmpty ? "商店" : "商店 (\(store.items.count))")
                .tag(PluginPageTab.store)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    // MARK: - 「已安装」页签

    @ViewBuilder
    private var installedTabContent: some View {
        installedStatusStrip

        if loader.requiresBundleEmbedToLoadPlugins && (loader.hasPendingBundleEmbedChanges || didTriggerEmbedOTA) {
            adHocEmbedBanner
        } else if loader.needsRestartToApplyChanges {
            restartRequiredBanner
        }

        if loader.records.isEmpty {
            installedEmptyCard
        } else {
            VStack(spacing: 0) {
                ForEach(Array(loader.records.enumerated()), id: \.element.id) { index, record in
                    installedPluginRow(record)
                    if index < loader.records.count - 1 {
                        Divider()
                            .padding(.leading, 64)
                    }
                }
            }
            .gnoixCard(radius: GnoixDS.cardRadius)
        }

        Text("Gnoix 插件用于扩展宿主自身能力，启停、更新或卸载后需重启生效。沙盒应用注入的 .dylib / .deb 请在「容器 → 设置」中管理。")
            .font(.system(size: 11.5))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.top, 2)
    }

    /// 紧凑单行状态栏（取代原先约 130pt 高的概览大卡片与独立更新横幅）
    private var installedStatusStrip: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Circle()
                    .fill(loader.enabledLoadedCount > 0 ? Color.green : Color.gray.opacity(0.6))
                    .frame(width: 7, height: 7)
                Text("已启用 \(loader.enabledLoadedCount)/\(loader.records.count)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.primary)
                    .monospacedDigit()
                Text("·")
                    .font(.system(size: 12))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
                Text("API v\(ModulePluginLoader.apiVersion)")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            Spacer(minLength: 6)

            if updater.availableUpdateCount > 0 {
                Button {
                    updateAllPlugins()
                } label: {
                    HStack(spacing: 4) {
                        if isUpdatingAll {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                            Text("更新中")
                        } else {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 11, weight: .semibold))
                            Text("全部更新 (\(updater.availableUpdateCount))")
                        }
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4.5)
                    .background(Color.blue, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isUpdatingAll)
            } else {
                Text("轻点管理 · 长按操作")
                    .font(.system(size: 11))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .gnoixCard(
            radius: 12,
            accentBorder: updater.availableUpdateCount > 0 ? Color.blue.opacity(0.28) : nil,
            tintWash: updater.availableUpdateCount > 0 ? .blue : nil
        )
    }

    private var installedEmptyCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "shippingbox")
                .font(.system(size: 30))
                .foregroundColor(.secondary.opacity(0.6))
            Text("尚未安装 Gnoix 插件")
                .font(.system(size: 15, weight: .semibold))
            Text("宿主保持纯净微内核运行，支持从插件商店获取或导入本地 .gnoixplugin / .zip 包。")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 10) {
                Button {
                    pickAndInstallPlugin()
                } label: {
                    Label(isImporting ? "导入中..." : "导入本地插件", systemImage: "plus.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 8)
                        .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isImporting)

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        activeTab = .store
                    }
                } label: {
                    Label("前往商店", systemImage: "bag.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 8)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 16)
        .gnoixCard(radius: GnoixDS.cardRadius)
    }

    @ViewBuilder
    private func installedPluginRow(_ record: GnoixPluginRecord) -> some View {
        let candidate = updater.updateCandidate(for: record.id)
        let state = updater.installState(for: record.id)
        let settingsCount = ModuleSettingsRegistry.shared.entries(for: record.id).count
        let alertBadge = nonNominalStatusBadge(for: record, state: state)
        let subtitle = installedRowSubtitle(for: record, state: state)

        HStack(spacing: 12) {
            // 点击左侧主体进入详情与设置
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                selectedPluginForSheet = SelectedPluginSheetItem(id: record.id)
            } label: {
                HStack(spacing: 12) {
                    PluginIconBadge(
                        record: record,
                        size: 40,
                        cornerRadius: 10,
                        iconFontSize: 17,
                        dotSize: 9
                    )

                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 6) {
                            Text(record.name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(record.isEnabled ? .primary : .secondary)
                                .lineLimit(1)

                            Text(candidate != nil ? "v\(record.version) → v\(candidate!.latestVersion)" : "v\(record.version)")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundColor(candidate != nil ? .green : .secondary)
                                .lineLimit(1)

                            if let alertBadge {
                                Text(alertBadge.text)
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundColor(alertBadge.color)
                                    .padding(.horizontal, 5.5)
                                    .padding(.vertical, 1.5)
                                    .background(alertBadge.color.opacity(0.14), in: Capsule())
                                    .lineLimit(1)
                            }
                        }

                        Text(subtitle.text)
                            .font(.system(size: 12))
                            .foregroundColor(subtitle.color)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // 右侧 App Store 风格紧凑胶囊动作
            installedRowTrailingAction(
                record: record,
                candidate: candidate,
                state: state,
                settingsCount: settingsCount
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .opacity(record.isEnabled ? 1.0 : 0.8)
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

    @ViewBuilder
    private func installedRowTrailingAction(
        record: GnoixPluginRecord,
        candidate: PluginUpdateCandidate?,
        state: PluginUpdateInstallState,
        settingsCount: Int
    ) -> some View {
        switch state {
        case .downloading(let progress):
            progressCapsule(label: "\(Int(progress * 100))%")
        case .verifying, .installing:
            progressCapsule(label: "安装中")
        default:
            if let candidate, candidate.isAPICompatible {
                Button {
                    updateSinglePlugin(id: record.id)
                } label: {
                    Text("更新")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 5.5)
                        .background(Color.blue, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isUpdatingAll)
            } else if let candidate, !candidate.isAPICompatible {
                Text("不兼容")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .background(Color.orange.opacity(0.13), in: Capsule())
            } else {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    selectedPluginForSheet = SelectedPluginSheetItem(id: record.id)
                } label: {
                    HStack(spacing: 3.5) {
                        if settingsCount > 0 {
                            Image(systemName: "gearshape.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        Text(settingsCount > 0 ? "设置" : "管理")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(settingsCount > 0 ? .accentColor : .secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5.5)
                    .background(
                        settingsCount > 0 ? Color.accentColor.opacity(0.12) : Color(UIColor.tertiarySystemFill),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func installedRowSubtitle(
        for record: GnoixPluginRecord,
        state: PluginUpdateInstallState
    ) -> (text: String, color: Color) {
        switch state {
        case .completed, .failed:
            return (
                PluginVisualMeta.compactSubtitle(for: record, state: state),
                PluginVisualMeta.compactSubtitleColor(for: record, state: state)
            )
        default:
            break
        }

        if loader.pendingRemoveEmbeddedPluginIDs.contains(record.id)
            || (record.source == .installed && loader.requiresBundleEmbedToLoadPlugins)
            || !record.isEnabled {
            return (
                PluginVisualMeta.compactSubtitle(for: record, state: state),
                PluginVisualMeta.compactSubtitleColor(for: record, state: state)
            )
        }

        switch record.outcome {
        case .loaded:
            if let details = record.details?.trimmingCharacters(in: .whitespacesAndNewlines), !details.isEmpty {
                return (details, .secondary)
            }
            return ("\(record.id) · \(record.source.label)", .secondary)
        case .skipped, .failed:
            return (
                PluginVisualMeta.compactSubtitle(for: record, state: state),
                PluginVisualMeta.compactSubtitleColor(for: record, state: state)
            )
        }
    }

    /// 仅在非正常稳态时展示紧凑状态角标，保持已正常加载的行简洁利落
    private func nonNominalStatusBadge(
        for record: GnoixPluginRecord,
        state: PluginUpdateInstallState
    ) -> (text: String, color: Color)? {
        switch state {
        case .completed:
            return ("待重启", .green)
        case .failed:
            return ("更新失败", .red)
        case .downloading, .verifying, .installing, .idle:
            break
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
            return nil
        case .skipped:
            return ("已跳过", .orange)
        case .failed:
            return ("异常", .red)
        @unknown default:
            return ("未知", .gray)
        }
    }

    // MARK: - 「商店」页签（官方商店模式基础）

    private var availableStoreCategories: [PluginStoreCategory] {
        let present = Set(store.items.map { $0.category })
        return [.all] + PluginStoreCategory.allCases.filter { $0 != .all && present.contains($0) }
    }

    private var filteredStoreItems: [PluginStoreItem] {
        let query = storeSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.items.filter { item in
            let matchesCategory = (selectedCategory == .all || item.category == selectedCategory)
            guard matchesCategory else { return false }
            if query.isEmpty { return true }
            return item.name.lowercased().contains(query)
                || item.id.lowercased().contains(query)
                || (item.summary?.lowercased().contains(query) ?? false)
                || (item.author?.lowercased().contains(query) ?? false)
        }
    }

    @ViewBuilder
    private var storeTabContent: some View {
        storeSearchAndSourceBar

        if !store.items.isEmpty && availableStoreCategories.count > 2 {
            storeCategoryChipsBar
        }

        if store.isRefreshing && store.items.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在同步插件商店目录...")
                    .font(.system(size: 12.5))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 36)
            .gnoixCard(radius: GnoixDS.cardRadius)
        } else if store.sources.isEmpty || store.enabledSourceCount == 0 {
            storeEmptyReadyCard
        } else if let error = store.lastError, store.items.isEmpty {
            storeErrorCard(error)
        } else if filteredStoreItems.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 24))
                    .foregroundColor(.secondary.opacity(0.6))
                Text(store.items.isEmpty ? "当前插件源暂无可用插件" : "未找到匹配的插件")
                    .font(.system(size: 14, weight: .semibold))
                if !storeSearchText.isEmpty || selectedCategory != .all {
                    Button("清除筛选") {
                        storeSearchText = ""
                        selectedCategory = .all
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
            .gnoixCard(radius: GnoixDS.cardRadius)
        } else {
            VStack(spacing: 0) {
                ForEach(Array(filteredStoreItems.enumerated()), id: \.element.id) { index, item in
                    storePluginRow(item)
                    if index < filteredStoreItems.count - 1 {
                        Divider()
                            .padding(.leading, 64)
                    }
                }
            }
            .gnoixCard(radius: GnoixDS.cardRadius)
        }

        Text("所有商店插件均强制通过 HTTPS 下载、SHA-256 完整性校验及 API 契约版本检查后才会安装。")
            .font(.system(size: 11.5))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.top, 2)
    }

    private var storeSearchAndSourceBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.secondary)
                TextField("搜索插件...", text: $storeSearchText)
                    .font(.system(size: 13.5))
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                if !storeSearchText.isEmpty {
                    Button {
                        storeSearchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .gnoixCard(radius: 11)

            Button {
                showingSourcesSheet = true
            } label: {
                HStack(spacing: 4.5) {
                    Image(systemName: "tray.full.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text("插件源")
                        .font(.system(size: 12.5, weight: .semibold))
                    if store.sources.count > 0 {
                        Text("\(store.enabledSourceCount)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor, in: Capsule())
                    }
                }
                .foregroundColor(.primary)
                .padding(.horizontal, 11)
                .padding(.vertical, 7.5)
                .gnoixCard(radius: 11)
            }
            .buttonStyle(.plain)
        }
    }

    private var storeCategoryChipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(availableStoreCategories) { category in
                    let isSelected = selectedCategory == category
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            selectedCategory = category
                        }
                    } label: {
                        Text(category.title)
                            .font(.system(size: 12, weight: isSelected ? .bold : .medium))
                            .foregroundColor(isSelected ? .white : .secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5.5)
                            .background(
                                isSelected ? Color.accentColor : Color(UIColor.secondarySystemGroupedBackground),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .stroke(isSelected ? Color.clear : GnoixDS.cardBorder, lineWidth: 0.6)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 1)
        }
    }

    @ViewBuilder
    private func storePluginRow(_ item: PluginStoreItem) -> some View {
        let installed = loader.records.first { $0.id.caseInsensitiveCompare(item.id) == .orderedSame }
        let state = updater.installState(for: item.id)
        let hasUpdate = installed.map { PluginUpdateService.isVersionNewer(item.version, than: $0.version) } ?? false
        let fallbackMeta = [item.author, item.formattedSize, item.sourceName]
            .compactMap { value -> String? in
                guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
                return v
            }
            .joined(separator: " · ")

        HStack(spacing: 12) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                selectedStoreItemForSheet = item
            } label: {
                HStack(spacing: 12) {
                    StorePluginIconBadge(
                        item: item,
                        size: 40,
                        cornerRadius: 10,
                        iconFontSize: 17
                    )

                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 5.5) {
                            Text(item.name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.primary)
                                .lineLimit(1)

                            Text("v\(item.version)")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundColor(hasUpdate ? .green : .secondary)
                                .lineLimit(1)

                            if item.isOfficialSource {
                                Text("官方")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundColor(.indigo)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.indigo.opacity(0.13), in: Capsule())
                            }
                        }

                        Text(item.summary ?? fallbackMeta)
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            storeRowTrailingAction(item: item, installed: installed, hasUpdate: hasUpdate, state: state)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func storeRowTrailingAction(
        item: PluginStoreItem,
        installed: GnoixPluginRecord?,
        hasUpdate: Bool,
        state: PluginUpdateInstallState
    ) -> some View {
        switch state {
        case .downloading(let progress):
            progressCapsule(label: "\(Int(progress * 100))%")
        case .verifying, .installing:
            progressCapsule(label: "安装中")
        default:
            if !item.isAPICompatible {
                Text("不兼容")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .background(Color.orange.opacity(0.13), in: Capsule())
            } else if let installed, !hasUpdate {
                Button {
                    selectedPluginForSheet = SelectedPluginSheetItem(id: installed.id)
                } label: {
                    Text("已安装")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5.5)
                        .background(Color(UIColor.tertiarySystemFill), in: Capsule())
                }
                .buttonStyle(.plain)
            } else if hasUpdate {
                Button {
                    installStoreItem(item)
                } label: {
                    Text("更新")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 5.5)
                        .background(Color.blue, in: Capsule())
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    installStoreItem(item)
                } label: {
                    Text("获取")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundColor(.blue)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 5.5)
                        .background(Color.blue.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var storeEmptyReadyCard: some View {
        let suggestions = store.suggestedSourcesFromInstalledPlugins()
        return VStack(spacing: 11) {
            GnoixSoftIconBadge(
                icon: "bag.fill",
                colors: [.blue, .indigo],
                size: 42,
                iconSize: 18,
                cornerRadius: 12
            )
            Text("插件商店已就绪")
                .font(.system(size: 15.5, weight: .bold))
            Text("支持订阅标准 HTTPS index.json 插件源，亦已预留官方商店接入能力。添加插件源后即可浏览并一键校验安装插件。")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 10) {
                Button {
                    showingSourcesSheet = true
                } label: {
                    Label("添加插件源", systemImage: "plus.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 8)
                        .background(Color.blue, in: Capsule())
                }
                .buttonStyle(.plain)

                if let first = suggestions.first {
                    Button {
                        importSuggestedSource(name: first.name, url: first.url)
                    } label: {
                        Label("导入索引源", systemImage: "arrow.down.doc.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.indigo)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.indigo.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .padding(.horizontal, 18)
        .gnoixCard(radius: GnoixDS.cardRadius, tintWash: .indigo)
    }

    private func storeErrorCard(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 26))
                .foregroundColor(.orange)
            Text("商店目录加载失败")
                .font(.system(size: 14.5, weight: .semibold))
            Text(message)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("重试") {
                    Task { await store.refreshCatalog(force: true) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("管理插件源") {
                    showingSourcesSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .padding(.horizontal, 16)
        .gnoixCard(radius: GnoixDS.cardRadius)
    }

    private func progressCapsule(label: String) -> some View {
        HStack(spacing: 4) {
            ProgressView()
                .controlSize(.mini)
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(.blue)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background(Color.blue.opacity(0.11), in: Capsule())
    }

    // MARK: - 条件横幅（紧凑版）

    private var adHocEmbedBanner: some View {
        let summary = loader.pendingBundleEmbedSummary()
        let pendingTotal = summary.toAddOrUpdate.count + summary.toRemove.count
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                GnoixSoftIconBadge(
                    icon: "shippingbox.and.arrow.backward.fill",
                    colors: [.orange, .pink],
                    size: 32,
                    iconSize: 14,
                    cornerRadius: 9
                )

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(pendingTotal > 0 ? "有 \(pendingTotal) 项插件待内嵌至安装包" : "内嵌重签包已就绪")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundColor(.primary)
                    Text("分发证书宿主无 get-task-allow，需写入 App 包并重签覆盖安装后生效")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !summary.toAddOrUpdate.isEmpty || !summary.toRemove.isEmpty {
                let addNames = summary.toAddOrUpdate.map { "\($0.name) v\($0.version)" }.joined(separator: "、")
                let removeNames = summary.toRemove.map { $0.name }.joined(separator: "、")
                VStack(alignment: .leading, spacing: 2) {
                    if !addNames.isEmpty {
                        Text("待内嵌/更新：\(addNames)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.orange)
                    }
                    if !removeNames.isEmpty {
                        Text("待移除：\(removeNames)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.red)
                    }
                }
            }

            if isEmbeddingPlugins && !embedStatusText.isEmpty {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.small)
                    Text(embedStatusText)
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }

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
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8.5)
                .background(
                    LinearGradient(colors: [.orange, .pink], startPoint: .leading, endPoint: .trailing)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(GnoixPressButtonStyle())
            .disabled(isEmbeddingPlugins)

            if didTriggerEmbedOTA {
                Button {
                    OTAInstallerService.shared.openSafariInstallPage()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "safari.fill")
                            .font(.system(size: 11.5))
                        Text("若未弹出安装确认，点击在 Safari 中打开安装页")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundColor(.accentColor)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(11)
        .gnoixCard(radius: 13, accentBorder: Color.orange.opacity(0.35), tintWash: .orange)
    }

    private var restartRequiredBanner: some View {
        HStack(spacing: 9) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.system(size: 17))
                .foregroundColor(.orange)
            Text("插件变更已保存，彻底退出并重新打开 Gnoix 后生效")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.primary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.orange.opacity(0.24), lineWidth: 0.7)
        )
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
                let msg = loader.requiresBundleEmbedToLoadPlugins
                    ? "「\(manifest.name)」v\(manifest.version) 已下载暂存。\n请点击本页顶部的「内嵌插件并重签安装」覆盖当前 Gnoix 后生效。"
                    : "「\(manifest.name)」已更新至 v\(manifest.version) 并完成同源重签。\n请彻底退出并重新打开 Gnoix 生效。"
                GnoixToastCenter.shared.showSuccess(msg, title: "插件更新完成")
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
            let tail = loader.requiresBundleEmbedToLoadPlugins
                ? "。\n请点击本页顶部的「内嵌插件并重签安装」覆盖当前 Gnoix 后生效。"
                : "。\n请彻底退出并重新打开 Gnoix 生效。"
            if result.failed == 0 {
                GnoixToastCenter.shared.showSuccess(
                    "成功更新 \(result.succeeded) 个插件" + tail,
                    title: "全部插件已更新"
                )
            } else {
                alertTitle = "部分插件更新完成"
                alertMessage = "成功更新 \(result.succeeded) 个插件，失败 \(result.failed) 个。"
                showingAlert = true
            }
        }
    }

    private func installStoreItem(_ item: PluginStoreItem) {
        Task { @MainActor in
            do {
                let manifest = try await store.install(item: item)
                selectedStoreItemForSheet = nil
                var msg = loader.requiresBundleEmbedToLoadPlugins
                    ? "「\(manifest.name)」v\(manifest.version) 已下载暂存。\n由于当前为分发证书，请切回「已安装」点击「内嵌插件并重签安装」后生效。"
                    : "「\(manifest.name)」v\(manifest.version) 已校验并安装。\n请彻底退出并重新打开 Gnoix 生效。"
                if let notice = loader.lastInstallResignNotice, !notice.isEmpty && !loader.requiresBundleEmbedToLoadPlugins {
                    msg += "\n\n" + notice
                }
                GnoixToastCenter.shared.showSuccess(msg, title: "安装完成")
            } catch {
                alertTitle = "安装失败"
                alertMessage = error.localizedDescription
                showingAlert = true
            }
        }
    }

    private func importSuggestedSource(name: String, url: String) {
        do {
            try store.addSource(name: name, urlString: url)
            Task {
                await store.refreshCatalog(force: true)
            }
        } catch {
            alertTitle = "添加插件源失败"
            alertMessage = error.localizedDescription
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
                    let manifest = try await loader.installPluginAsync(from: targetURL)
                    var msg = loader.requiresBundleEmbedToLoadPlugins
                        ? "已暂存 Gnoix 插件「\(manifest.name)」(v\(manifest.version))。\n由于当前为分发证书（无 get-task-allow），请点击插件页顶部的「内嵌插件并重签安装」将插件写入安装包并覆盖安装后加载。"
                        : "已安装 Gnoix 插件「\(manifest.name)」(v\(manifest.version))。\n请彻底退出并重新打开 Gnoix 以加载该插件。"
                    if let notice = loader.lastInstallResignNotice, !notice.isEmpty && !loader.requiresBundleEmbedToLoadPlugins {
                        msg += "\n\n" + notice
                    }
                    GnoixToastCenter.shared.showSuccess(msg, title: "导入成功")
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

// MARK: - 商店插件详情 Sheet

struct PluginStoreDetailSheet: View {
    let item: PluginStoreItem
    let onInstall: (PluginStoreItem) -> Void
    let onOpenInstalled: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var loader = ModulePluginLoader.shared
    @ObservedObject private var updater = PluginUpdateService.shared

    var body: some View {
        let installed = loader.records.first { $0.id.caseInsensitiveCompare(item.id) == .orderedSame }
        let hasUpdate = installed.map { PluginUpdateService.isVersionNewer(item.version, than: $0.version) } ?? false
        let state = updater.installState(for: item.id)

        NavigationStack {
            List {
                Section {
                    HStack(spacing: 13) {
                        StorePluginIconBadge(item: item, size: 52, cornerRadius: 13, iconFontSize: 22)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(item.name)
                                    .font(.system(size: 17.5, weight: .bold))
                                if item.isOfficialSource {
                                    Text("官方")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundColor(.indigo)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.indigo.opacity(0.13), in: Capsule())
                                }
                            }

                            HStack(spacing: 6) {
                                Text("v\(item.version)")
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundColor(.secondary)
                                Text(item.category.title)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.secondary)
                                if let size = item.formattedSize {
                                    Text("· \(size)")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(.secondary)
                                }
                            }

                            if let author = item.author, !author.isEmpty {
                                Text(author)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Color(UIColor.tertiaryLabel))
                            }
                        }

                        Spacer(minLength: 4)
                    }
                    .padding(.vertical, 3)

                    actionButton(installed: installed, hasUpdate: hasUpdate, state: state)
                }

                if let summary = item.summary, !summary.isEmpty {
                    Section("简介") {
                        Text(summary)
                            .font(.system(size: 13.5))
                            .foregroundColor(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if let changelog = item.changelog, !changelog.isEmpty {
                    Section("更新说明") {
                        Text(changelog)
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Section("包信息与校验") {
                    detailInfoRow(label: "插件 ID", value: item.id, monospaced: true)
                    detailInfoRow(label: "来源", value: item.sourceName)
                    detailInfoRow(
                        label: "契约版本",
                        value: item.isAPICompatible ? "API v\(item.apiVersion)（兼容）" : "API v\(item.apiVersion)（不兼容宿主 v\(ModulePluginLoader.apiVersion)）",
                        valueColor: item.isAPICompatible ? .secondary : .orange
                    )
                    detailInfoRow(label: "SHA-256", value: String(item.sha256.prefix(16)) + "…", monospaced: true)
                    if let updatedAt = item.updatedAt, !updatedAt.isEmpty {
                        detailInfoRow(label: "更新时间", value: String(updatedAt.prefix(10)), monospaced: true)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .font(.system(size: 15, weight: .semibold))
                }
            }
        }
    }

    @ViewBuilder
    private func actionButton(
        installed: GnoixPluginRecord?,
        hasUpdate: Bool,
        state: PluginUpdateInstallState
    ) -> some View {
        switch state {
        case .downloading(let progress):
            HStack {
                Spacer()
                ProgressView()
                    .controlSize(.small)
                Text("下载中 \(Int(progress * 100))%")
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundColor(.blue)
                Spacer()
            }
            .padding(.vertical, 4)
        case .verifying, .installing:
            HStack {
                Spacer()
                ProgressView()
                    .controlSize(.small)
                Text("正在校验并安装...")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.vertical, 4)
        default:
            if !item.isAPICompatible {
                Text("API 版本不兼容，请先升级宿主")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.orange)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            } else if let installed, !hasUpdate {
                Button {
                    onOpenInstalled(installed.id)
                } label: {
                    Text("管理已安装插件")
                        .font(.system(size: 14.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
            } else {
                Button {
                    onInstall(item)
                } label: {
                    Text(hasUpdate ? "更新至 v\(item.version)" : "获取并安装")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Color.blue, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 10, trailing: 16))
            }
        }
    }

    private func detailInfoRow(
        label: String,
        value: String,
        monospaced: Bool = false,
        valueColor: Color = .secondary
    ) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 14))
                .foregroundColor(.primary)
            Spacer()
            Text(value)
                .font(.system(size: 13, design: monospaced ? .monospaced : .default))
                .foregroundColor(valueColor)
                .lineLimit(1)
        }
    }
}

// MARK: - 插件源管理 Sheet

struct PluginStoreSourcesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = PluginStoreService.shared

    @State private var newURLText: String = ""
    @State private var newNameText: String = ""
    @State private var formError: String?

    var body: some View {
        let suggestions = store.suggestedSourcesFromInstalledPlugins()

        NavigationStack {
            List {
                Section {
                    TextField("https://example.com/plugins/index.json", text: $newURLText)
                        .font(.system(size: 13.5, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .disableAutocorrection(true)

                    TextField("名称（可选，默认使用域名）", text: $newNameText)
                        .font(.system(size: 14))

                    Button {
                        addSource()
                    } label: {
                        HStack {
                            Image(systemName: "plus.circle.fill")
                            Text("添加并同步")
                                .font(.system(size: 14.5, weight: .semibold))
                        }
                    }
                    .disabled(newURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let formError {
                        Text(formError)
                            .font(.system(size: 12))
                            .foregroundColor(.red)
                    }
                } header: {
                    Text("添加插件源")
                } footer: {
                    Text("支持标准的 Gnoix 聚合索引 JSON（仅限 HTTPS）。未来启用官方商店后会自动出现在下方。")
                        .font(.system(size: 11.5))
                }

                if !suggestions.isEmpty {
                    Section("从已安装插件发现") {
                        ForEach(suggestions, id: \.url) { suggestion in
                            Button {
                                do {
                                    formError = nil
                                    try store.addSource(name: suggestion.name, urlString: suggestion.url)
                                    Task { await store.refreshCatalog(force: true) }
                                } catch {
                                    formError = error.localizedDescription
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "arrow.down.doc.fill")
                                        .foregroundColor(.indigo)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(suggestion.name)
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundColor(.primary)
                                        Text(suggestion.url)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text("添加")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(.indigo)
                                }
                            }
                        }
                    }
                }

                Section("已订阅插件源") {
                    if store.sources.isEmpty {
                        Text("尚未添加插件源")
                            .font(.system(size: 13.5))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(store.sources) { source in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2.5) {
                                    HStack(spacing: 6) {
                                        Text(source.name)
                                            .font(.system(size: 14.5, weight: .medium))
                                            .lineLimit(1)
                                        if source.isOfficial {
                                            Text("官方")
                                                .font(.system(size: 9.5, weight: .bold))
                                                .foregroundColor(.indigo)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1.5)
                                                .background(Color.indigo.opacity(0.13), in: Capsule())
                                        }
                                    }
                                    Text(source.url)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Toggle("", isOn: Binding(
                                    get: { source.isEnabled },
                                    set: { enabled in
                                        store.setSourceEnabled(enabled, id: source.id)
                                        Task { await store.refreshCatalog(force: true) }
                                    }
                                ))
                                .labelsHidden()
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                if !source.isOfficial {
                                    Button(role: .destructive) {
                                        store.removeSource(id: source.id)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("插件源管理")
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

    private func addSource() {
        do {
            formError = nil
            try store.addSource(name: newNameText, urlString: newURLText)
            newURLText = ""
            newNameText = ""
            Task {
                await store.refreshCatalog(force: true)
            }
        } catch {
            formError = error.localizedDescription
        }
    }
}

// MARK: - 点击插件弹出的详情、设置与管理 Sheet

struct PluginDetailSheetView: View {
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
            .task(id: pluginID) {
                _ = await ModulePluginLoader.shared.ensureDeferredPluginLoadedAsync(id: pluginID)
            }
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
                            size: 52,
                            cornerRadius: 13,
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
enum PluginVisualMeta {
    static func style(for id: String) -> (symbol: String, colors: [Color]) {
        switch id.lowercased() {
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
        case "tvbox-runtime":
            return ("cpu.fill", [.indigo, .purple])
        case "minimuxer":
            return ("cable.connector", [.teal, .blue])
        case "threeappbypass":
            return ("bolt.shield.fill", [.orange, .yellow])
        case "proxyvpn":
            return ("network.badge.shield.half.filled", [.cyan, .blue])
        case "mcp":
            return ("terminal.fill", [.purple, .indigo])
        case "video":
            return ("play.tv.fill", [.blue, .cyan])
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
                        .stroke(Color(UIColor.secondarySystemGroupedBackground), lineWidth: 1.6)
                )
                .offset(x: 2, y: 2)
        }
    }
}

struct StorePluginIconBadge: View {
    let item: PluginStoreItem
    let size: CGFloat
    let cornerRadius: CGFloat
    let iconFontSize: CGFloat

    var body: some View {
        let style = PluginVisualMeta.style(for: item.id)
        let symbolName: String = {
            if let custom = item.iconSymbol, !custom.isEmpty, UIImage(systemName: custom) != nil {
                return custom
            }
            return style.symbol
        }()

        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(
                LinearGradient(
                    colors: style.colors,
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: symbolName)
                    .font(.system(size: iconFontSize, weight: .semibold))
                    .foregroundColor(.white)
            )
    }
}
