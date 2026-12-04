//
//  GnoixMultitaskSettingsView.swift
//  Gnoix
//
//  多任务与沙盒设置界面（Apple 原生精致风格，支持原生后台卡片与虚拟浮窗双模式）
//

import SwiftUI
import UniformTypeIdentifiers

public struct GnoixMultitaskSettingsView: View {
    @ObservedObject private var multitaskManager = GnoixMultitaskManager.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    @ObservedObject private var switcherPluginManager = GnoixSwitcherPluginManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showingResetAlert = false
    @State private var showingDiagnosisDetail = false
    @State private var showingCertDiagnosis = false
    @State private var showingMigrationGuide = false
    @State private var showingExportNameAlert = false
    @State private var showIdentityTechnicalDetails = false
    @State private var exportFileNameInput = ""
    @State private var migrationMessage: String?
    @State private var isMigrating = false
    @State private var pluginStatusMessage: String?
    @State private var isImportingPlugin = false

    private let showsDoneButton: Bool

    private let scalePresets: [(title: String, value: Double)] = [
        ("125%", 1.25),
        ("100%", 1.0),
        ("85%", 0.85),
        ("75%", 0.75),
        ("70%", 0.70),
        ("50%", 0.50),
    ]

    public init(showsDoneButton: Bool = true) {
        self.showsDoneButton = showsDoneButton
    }

    public var body: some View {
        Group {
            if showsDoneButton {
                NavigationStack {
                    settingsList
                }
            } else {
                settingsList
            }
        }
    }

    // MARK: - 当前启动模式计算属性

    /// 0 = 经典单开, 1 = 虚拟浮窗(或普通iPhone浮窗), 2 = 原生后台卡片(或普通iPhone全屏多任务)
    private var selectedLaunchCardIndex: Int {
        if !multitaskManager.preferMultitaskLaunch {
            return 0
        }
        if multitaskManager.supportsNativeWindowMode {
            return multitaskManager.multitaskMode == .nativeWindow ? 2 : 1
        }
        return multitaskManager.defaultLaunchFullscreen ? 2 : 1
    }

    private var isActiveNativeCardMode: Bool {
        multitaskManager.preferMultitaskLaunch
            && multitaskManager.supportsNativeWindowMode
            && multitaskManager.multitaskMode == .nativeWindow
    }

    private func selectLaunchCard(_ index: Int) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
            switch index {
            case 0:
                multitaskManager.preferMultitaskLaunch = false
            case 1:
                multitaskManager.preferMultitaskLaunch = true
                multitaskManager.multitaskMode = .virtualWindow
                if !multitaskManager.supportsNativeWindowMode {
                    multitaskManager.defaultLaunchFullscreen = false
                }
            case 2:
                multitaskManager.preferMultitaskLaunch = true
                if multitaskManager.supportsNativeWindowMode {
                    multitaskManager.multitaskMode = .nativeWindow
                } else {
                    multitaskManager.multitaskMode = .virtualWindow
                    multitaskManager.defaultLaunchFullscreen = true
                }
            default:
                break
            }
        }
    }

    // MARK: - 数据备份迁移逻辑

    private func promptExportBackup() {
        guard !isMigrating else { return }
        exportFileNameInput = HostMigrationService.shared.generateDefaultBackupFileName()
        showingExportNameAlert = true
    }

    private func startExportBackup(customName: String) {
        guard !isMigrating else { return }
        isMigrating = true
        migrationMessage = "正在打包沙盒数据…"
        Task.detached(priority: .userInitiated) {
            do {
                let url = try HostMigrationService.shared.exportBackup(customFileName: customName)
                await MainActor.run {
                    self.migrationMessage = "打包完成，请选择保存位置…"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        DocumentPickerHelper.exportDocuments(urls: [url], asCopy: true) { success in
                            self.isMigrating = false
                            if success {
                                self.migrationMessage = "备份已成功导出至所选路径"
                            } else {
                                self.migrationMessage = "已取消保存（App Group 中已保留副本）"
                            }
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.isMigrating = false
                    self.migrationMessage = "导出失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func pickAndImportBackup() {
        guard !isMigrating else { return }
        DocumentPickerHelper.pickDocument(contentTypes: [.zip], asCopy: true) { url in
            let access = url.startAccessingSecurityScopedResource()
            let staged = (try? DocumentPickerHelper.stageFileToSandboxSafely(from: url, subdirectory: "PickedFiles")) ?? url
            if access { url.stopAccessingSecurityScopedResource() }
            isMigrating = true
            migrationMessage = "正在导入…"
            Task.detached(priority: .userInitiated) {
                do {
                    let result = try HostMigrationService.shared.importBackup(at: staged)
                    await MainActor.run {
                        isMigrating = false
                        migrationMessage = "已完整恢复 \(result.restored) 项数据与存档，应用列表已自动刷新"
                    }
                } catch {
                    await MainActor.run {
                        isMigrating = false
                        migrationMessage = "导入失败：\(error.localizedDescription)"
                    }
                }
            }
        } onCancel: {}
    }

    // MARK: - 主体列表

    private var settingsList: some View {
        List {
            // 0. 顶部状态仪表盘（2 列精致状态卡）
            Section {
                topStatusDashboard
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
            }

            // 1. 启动模式（三格视觉模式卡片）
            Section {
                launchModeSelectorCards
                    .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))

                // 虚拟窗口专属精调参数（原生卡片与单开模式下自动隐藏，保持界面极简）
                if multitaskManager.preferMultitaskLaunch && !isActiveNativeCardMode {
                    if multitaskManager.supportsNativeWindowMode {
                        HStack {
                            settingsIconBadge(systemName: "rectangle.expand.vertical", colors: [.blue, .cyan])
                            Text("窗口初始形态")
                            Spacer()
                            Picker("", selection: $multitaskManager.defaultLaunchFullscreen) {
                                Text("悬浮窗").tag(false)
                                Text("全屏").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 148)
                        }
                    }

                    Picker(selection: $multitaskManager.defaultScaleRatio) {
                        ForEach(scalePresets, id: \.value) { preset in
                            Text(preset.title).tag(preset.value)
                        }
                    } label: {
                        settingsRowLabel("画面缩放", systemName: "aspectratio", colors: [.purple, .indigo])
                    }

                    Toggle(isOn: $multitaskManager.bottomWindowBar) {
                        settingsRowLabel("底部窗口控制栏", systemName: "dock.rectangle", colors: [.blue, .indigo])
                    }
                    .tint(.blue)

                    Toggle(isOn: $multitaskManager.onlyOneAppOnStage) {
                        settingsRowLabel("台前单窗口聚焦", systemName: "rectangle.inset.filled", colors: [.teal, .blue])
                    }
                    .tint(.blue)
                }
            } header: {
                Text("启动模式")
            } footer: {
                Text(launchModeFooterDescription)
            }

            // 2. 运行中任务（有活跃进程时置顶呈现）
            if !multitaskManager.sessions.isEmpty {
                Section {
                    ForEach(multitaskManager.sessions) { session in
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                                if isActiveNativeCardMode {
                                    multitaskManager.openInNativeWindow(sessionID: session.id)
                                } else {
                                    multitaskManager.restoreAndFocus(sessionID: session.id)
                                }
                            }
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.blue.opacity(0.12))
                                        .frame(width: 30, height: 30)
                                    Circle()
                                        .fill(session.errorMessage != nil ? Color.red : (session.isLoading ? Color.orange : Color.green))
                                        .frame(width: 9, height: 9)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(session.app.name)
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundColor(.primary)
                                    if session.sceneVC.pid > 0 {
                                        Text("PID \(session.sceneVC.pid)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(.secondary)
                                    }
                                }

                                Spacer()

                                Text(sessionStatusLabel(session))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(session.isInPiP ? .blue : .secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color(UIColor.tertiarySystemFill))
                                    .clipShape(Capsule())
                            }
                            .padding(.vertical, 2)
                        }
                    }

                    Button(role: .destructive) {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        multitaskManager.terminateAllSessions()
                    } label: {
                        HStack {
                            settingsIconBadge(systemName: "xmark.circle.fill", colors: [.red, .pink])
                            Text("结束全部运行中进程 (\(multitaskManager.sessions.count))")
                                .font(.system(size: 15, weight: .medium))
                        }
                    }
                } header: {
                    Text("运行中任务")
                }
            }

            // 3. 公共沙盒插件库（注入到沙盒应用，宿主不加载）
            Section {
                NavigationLink {
                    ContainerSharedTweakManagerView()
                } label: {
                    HStack(spacing: 12) {
                        settingsIconBadge(systemName: "tray.full.fill", colors: [.indigo, .purple])
                        VStack(alignment: .leading, spacing: 2) {
                            Text("公共沙盒插件库")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(.primary)
                            Text("注入沙盒应用 · 按应用勾选启用")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        let sharedCount = containerManager.getSharedTweaks().count
                        Text(sharedCount == 0 ? "未添加" : "\(sharedCount) 个")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(sharedCount == 0 ? .secondary : .orange)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background((sharedCount == 0 ? Color.secondary : Color.orange).opacity(0.12))
                            .clipShape(Capsule())
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("扩展与插件")
            } footer: {
                Text("沙盒插件只注入到沙盒应用内部，重启目标应用生效。扩展 Gnoix 自身的 .gnoixplugin 属于「Gnoix 插件」，请在「设置 → Gnoix 插件」中管理。")
            }

            // 4. 后台与显示
            Section {
                Toggle(isOn: $multitaskManager.defaultKeepAliveInBackground) {
                    settingsRowLabel("后台保活防冻结", systemName: "bolt.fill", colors: [.green, .mint])
                }
                .tint(.green)

                if multitaskManager.defaultKeepAliveInBackground {
                    Picker(selection: $multitaskManager.keepAliveTimeoutMinutes) {
                        Text("15 分钟").tag(15)
                        Text("30 分钟（推荐）").tag(30)
                        Text("60 分钟").tag(60)
                        Text("永久不关闭").tag(0)
                    } label: {
                        settingsRowLabel("保活定时关闭", systemName: "timer", colors: [.teal, .green])
                    }
                }

                Toggle(isOn: $multitaskManager.autoRestartAfterBackgroundTermination) {
                    settingsRowLabel("后台回收自动重启", systemName: "arrow.triangle.2.circlepath", colors: [.blue, .cyan])
                }
                .tint(.blue)

                Toggle(isOn: $multitaskManager.hideStatusBarInFullscreen) {
                    settingsRowLabel("全屏隐藏状态栏", systemName: "eye.slash.fill", colors: [.indigo, .blue])
                }
                .tint(.blue)

                Toggle(isOn: $multitaskManager.autoRelaunchOnCrash) {
                    settingsRowLabel("意外闪退自动重连", systemName: "arrow.clockwise", colors: [.orange, .yellow])
                }
                .tint(.orange)

                if !isActiveNativeCardMode {
                    Toggle(isOn: $multitaskManager.autoEndPiP) {
                        settingsRowLabel("返回前台自动结束画中画", systemName: "pip.exit", colors: [.blue, .purple])
                    }
                    .tint(.blue)
                }
            } header: {
                Text("后台与显示")
            } footer: {
                Text("开启「保活定时关闭」可在短时切出时保持多任务存活，超时后自动释放省电；开启「后台回收自动重启」后，即便子进程在后台被系统回收，返回前台时也会自动无感重新拉起。")
            }

            // 4.5 多任务界面形态（侧边栏 / 卡片切换器）
            Section {
                HStack {
                    settingsIconBadge(systemName: "rectangle.3.group.fill", colors: [.blue, .indigo])
                    Text("界面形态")
                    Spacer()
                    Picker("界面形态", selection: $multitaskManager.switcherForm) {
                        ForEach(GnoixMultitaskSwitcherForm.allCases) { form in
                            Text(form.shortTitle).tag(form)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 164)
                    .labelsHidden()
                }
            } header: {
                Text("多任务界面")
            } footer: {
                Text(multitaskManager.switcherForm.detail)
            }

            // 5. 侧边栏组件（宿主侧 .dylib，默认 LCSwitcher.dylib；与注入客态的沙盒插件完全不同）
            Section {
                Toggle(isOn: $switcherPluginManager.usePluginSidebar) {
                    settingsRowLabel("使用可替换侧边栏组件", systemName: "sidebar.right", colors: [.teal, .blue])
                }
                .tint(.blue)

                Toggle(isOn: $multitaskManager.enableSingleTaskQuickSwitcher) {
                    settingsRowLabel("单任务侧边快捷切换栏", systemName: "arrow.left.arrow.right", colors: [.blue, .teal])
                }
                .tint(.blue)

                if switcherPluginManager.usePluginSidebar || multitaskManager.enableSingleTaskQuickSwitcher {
                    HStack {
                        settingsRowLabel("当前侧边栏组件", systemName: "sparkle", colors: [.cyan, .blue])
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(switcherPluginManager.activePluginDisplayName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Text(switcherPluginManager.pendingRestartAfterSwap ? "重启 Gnoix 后生效" : (switcherPluginManager.isPluginLoadedInHost ? "运行中" : "按需加载"))
                                .font(.system(size: 11))
                                .foregroundColor(switcherPluginManager.pendingRestartAfterSwap ? .orange : .green)
                        }
                    }

                    Button {
                        if !switcherPluginManager.openPluginSettingsIfSupported() {
                            pluginStatusMessage = "当前自定义侧边栏组件未提供内置设置页，请在组件内或重启后调整。"
                        }
                    } label: {
                        HStack {
                            settingsRowLabel("液态边框与网格设置（组件内置）", systemName: "slider.horizontal.3", colors: [.purple, .indigo])
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                    }

                    Button {
                        guard !isImportingPlugin else { return }
                        let dylibType = UTType(filenameExtension: "dylib") ?? .data
                        DocumentPickerHelper.pickDocument(contentTypes: [dylibType, .data], asCopy: true) { url in
                            let access = url.startAccessingSecurityScopedResource()
                            let staged = (try? DocumentPickerHelper.stageFileToSandboxSafely(from: url, subdirectory: "PickedFiles")) ?? url
                            if access { url.stopAccessingSecurityScopedResource() }
                            isImportingPlugin = true
                            pluginStatusMessage = "正在校验并签名侧边栏组件…"
                            Task {
                                let res = await switcherPluginManager.importCustomPlugin(from: staged)
                                await MainActor.run {
                                    isImportingPlugin = false
                                    pluginStatusMessage = res.message
                                }
                            }
                        } onCancel: {}
                    } label: {
                        HStack {
                            settingsRowLabel(isImportingPlugin ? "正在导入组件…" : "导入 / 替换侧边栏组件 (.dylib)", systemName: "square.and.arrow.down.fill", colors: [.blue, .indigo])
                            Spacer()
                            if isImportingPlugin {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(isImportingPlugin)

                    if switcherPluginManager.isUsingCustomPlugin {
                        Button(role: .destructive) {
                            switcherPluginManager.resetToBuiltInPlugin()
                            pluginStatusMessage = "已恢复默认内置 LCSwitcher 组件，完全重启 Gnoix 后生效。"
                        } label: {
                            settingsRowLabel("恢复内置 LCSwitcher 组件", systemName: "arrow.counterclockwise", colors: [.orange, .red])
                        }
                    }
                }

                if let pluginStatusMessage {
                    Text(pluginStatusMessage)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 2)
                }
            } header: {
                Text("侧边栏组件（宿主 Dylib）")
            } footer: {
                Text("默认使用内置 LCSwitcher.dylib 接管多任务与单开侧边栏，可替换为兼容 LCSwitcher / LCOrbitMultitask 接口的 .dylib（如 LCFloatingMenu.dylib）。\n⚠️ 请勿导入为沙盒应用准备的 tweak 插件：它们会被加载进 Gnoix 宿主进程，可能导致启动异常。")
            }

            // 6. 旧版原生侧边栏设置（仅在用户关闭「插件化多任务侧边栏」回退原生 Dock 时展示）
            if !switcherPluginManager.usePluginSidebar && !isActiveNativeCardMode {
                Section {
                    HStack {
                        settingsIconBadge(systemName: "sidebar.right", colors: [.indigo, .purple])
                        Text("唤出方式")
                        Spacer()
                        Picker("", selection: $multitaskManager.sidebarStyle) {
                            ForEach(GnoixMultitaskSidebarStyle.allCases) { style in
                                Text(style.shortTitle).tag(style)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 164)
                    }

                    if multitaskManager.sidebarStyle == .floatingBead {
                        HStack {
                            settingsIconBadge(systemName: "sparkles", colors: [.cyan, .indigo])
                            Text("液态边框质感")
                            Spacer()
                            Picker("液态边框质感", selection: $multitaskManager.beadStyle) {
                                ForEach(GnoixBeadStyle.allCases) { style in
                                    Text(style.title).tag(style)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                settingsRowLabel("液态边框透明度", systemName: "circle.lefthalf.filled", colors: [.gray, .secondary])
                                Spacer()
                                Text("\(Int(round(multitaskManager.collapsedDockOpacity * 100)))%")
                                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .foregroundColor(.secondary)
                            }
                            Slider(value: $multitaskManager.collapsedDockOpacity, in: 0.4...1.0, step: 0.05)
                                .tint(.blue)
                        }
                        .padding(.vertical, 2)
                    }

                    Toggle(isOn: $multitaskManager.autoCollapseDockOnFullscreen) {
                        settingsRowLabel("全屏自动折叠侧边栏", systemName: "arrow.down.right.and.arrow.up.left", colors: [.blue, .cyan])
                    }
                    .tint(.blue)

                    if multitaskManager.sidebarStyle == .floatingBead {
                        Toggle(isOn: $multitaskManager.defaultDockCollapsed) {
                            settingsRowLabel("启动默认折叠侧边栏", systemName: "rectangle.on.rectangle", colors: [.purple, .pink])
                        }
                        .tint(.blue)

                        Toggle(isOn: $multitaskManager.rememberDockPosition) {
                            settingsRowLabel("记住悬浮停靠位置", systemName: "pin.fill", colors: [.orange, .red])
                        }
                        .tint(.blue)
                    }
                } header: {
                    Text("原生侧边栏（回退模式）")
                }
            }

            // 6. 数据与迁移（收拢技术细节至折叠项）
            Section {
                Button {
                    promptExportBackup()
                } label: {
                    HStack {
                        settingsRowLabel(isMigrating ? "正在打包备份…" : "导出当前实例备份", systemName: "square.and.arrow.up.fill", colors: [.blue, .cyan])
                        Spacer()
                        if isMigrating {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(isMigrating)

                Button {
                    pickAndImportBackup()
                } label: {
                    settingsRowLabel("从文件导入备份 (.zip)", systemName: "tray.and.arrow.down.fill", colors: [.green, .teal])
                }
                .disabled(isMigrating)

                Button {
                    showingMigrationGuide = true
                } label: {
                    settingsRowLabel("宿主 ID 规范化迁移引导", systemName: "arrow.triangle.2.circlepath", colors: [.indigo, .purple])
                }

                DisclosureGroup(isExpanded: $showIdentityTechnicalDetails) {
                    VStack(alignment: .leading, spacing: 6) {
                        technicalDetailRow(title: "当前宿主 ID", value: Bundle.main.bundleIdentifier ?? "—")
                        if let canonical = GnoixHostIdentity.canonicalBundleID {
                            technicalDetailRow(title: "规范宿主 ID", value: canonical)
                        }
                        let grantedGroups = GnoixRuntimeEntitlements.grantedAppGroups
                        technicalDetailRow(
                            title: "App Group",
                            value: grantedGroups.isEmpty ? "无（重签工具未保留）" : grantedGroups.joined(separator: ", "),
                            isWarning: grantedGroups.isEmpty
                        )
                    }
                    .padding(.vertical, 4)
                } label: {
                    settingsRowLabel("实例标识与权限详情", systemName: "info.circle.fill", colors: [.gray, .secondary])
                }

                if let migrationMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.blue)
                            .font(.system(size: 13))
                        Text(migrationMessage)
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("数据与备份")
            } footer: {
                Text("更换宿主 Bundle ID 后会形成新实例，可在此无损导出与导入沙盒应用及存档。")
            }

            // 7. 恢复默认
            Section {
                Button(role: .destructive) {
                    showingResetAlert = true
                } label: {
                    HStack {
                        Spacer()
                        Text("恢复默认多任务设置")
                            .font(.system(size: 15, weight: .medium))
                        Spacer()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("沙盒与多任务")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDoneButton {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .alert("恢复默认设置", isPresented: $showingResetAlert) {
            Button("取消", role: .cancel) {}
            Button("确定重置", role: .destructive) {
                multitaskManager.resetMultitaskSettings()
            }
        } message: {
            Text("将重置所有多任务窗口、后台保活与侧边栏设置。")
        }
        .alert("导出当前实例备份", isPresented: $showingExportNameAlert) {
            TextField("备份文件名", text: $exportFileNameInput)
            Button("取消", role: .cancel) {}
            Button("打包并选择保存位置") {
                startExportBackup(customName: exportFileNameInput)
            }
        } message: {
            Text("可自定义备份压缩包名称。打包完成后将唤起系统文件选择器供您保存。")
        }
        .sheet(isPresented: $showingMigrationGuide) {
            HostIdentityMigrationView()
        }
        .sheet(isPresented: $showingDiagnosisDetail) {
            diagnosisDetailSheet
        }
        .sheet(isPresented: $showingCertDiagnosis) {
            ContainerCertDiagnosisSheetView()
        }
    }

    // MARK: - 顶部双列状态卡片

    private var topStatusDashboard: some View {
        let diag = multitaskManager.multitaskDiagnosis
        let certDiag = containerManager.diagnoseCertificate()
        let showCertCard = !autoSignManager.hasCustomCertificate

        return HStack(spacing: 10) {
            // 左卡：多任务引擎
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showingDiagnosisDetail = true
            } label: {
                statusMiniCard(
                    icon: diag.isAvailable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: diag.isAvailable ? .green : .orange,
                    title: "多任务引擎",
                    subtitle: diag.badgeText,
                    isLoading: false
                )
            }
            .buttonStyle(.plain)

            // 右卡：免 JIT 证书
            if showCertCard {
                let isJITReady = certDiag.isConfigured && certDiag.isCertMatched
                let tint: Color = isJITReady ? .green : (!certDiag.isConfigured ? .blue : .orange)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    if isJITReady {
                        showingCertDiagnosis = true
                    } else {
                        guard !containerManager.isProcessing && !autoSignManager.isProcessing else { return }
                        Task {
                            let res = await containerManager.syncCertificateWithAutoHostResignFallback()
                            await MainActor.run {
                                containerManager.alertMessage = res.message
                                containerManager.showingAlert = true
                                if !res.success {
                                    showingCertDiagnosis = true
                                }
                            }
                        }
                    }
                } label: {
                    statusMiniCard(
                        icon: isJITReady ? "checkmark.seal.fill" : (!certDiag.isConfigured ? "bolt.shield.fill" : "exclamationmark.triangle.fill"),
                        tint: tint,
                        title: "免 JIT 证书",
                        subtitle: containerManager.isProcessing ? "同步中…" : (isJITReady ? "已就绪" : "点此同步"),
                        isLoading: containerManager.isProcessing
                    )
                }
                .buttonStyle(.plain)
                .disabled(containerManager.isProcessing || autoSignManager.isProcessing)
            }
        }
    }

    private func statusMiniCard(icon: String, tint: Color, title: String, subtitle: String, isLoading: Bool) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tint.opacity(0.14))
                    .frame(width: 36, height: 36)
                if isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(tint)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(tint)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Color(UIColor.tertiaryLabel))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 三格视觉启动模式卡片

    private var launchModeSelectorCards: some View {
        let supportsNative = multitaskManager.supportsNativeWindowMode
        let selected = selectedLaunchCardIndex

        return HStack(spacing: 10) {
            if supportsNative {
                modeOptionCard(
                    title: "原生卡片",
                    subtitle: "系统后台切换",
                    icon: "rectangle.stack.fill",
                    accent: .blue,
                    isSelected: selected == 2
                ) {
                    selectLaunchCard(2)
                }

                modeOptionCard(
                    title: "虚拟浮窗",
                    subtitle: "同屏缩放多开",
                    icon: "macwindow.on.rectangle",
                    accent: .purple,
                    isSelected: selected == 1
                ) {
                    selectLaunchCard(1)
                }

                modeOptionCard(
                    title: "经典单开",
                    subtitle: "全屏独享内存",
                    icon: "square.fill",
                    accent: .teal,
                    isSelected: selected == 0
                ) {
                    selectLaunchCard(0)
                }
            } else {
                modeOptionCard(
                    title: "多任务全屏",
                    subtitle: "全屏极速多开",
                    icon: "rectangle.expand.vertical",
                    accent: .blue,
                    isSelected: selected == 2
                ) {
                    selectLaunchCard(2)
                }

                modeOptionCard(
                    title: "多任务浮窗",
                    subtitle: "同屏悬浮缩放",
                    icon: "macwindow.on.rectangle",
                    accent: .purple,
                    isSelected: selected == 1
                ) {
                    selectLaunchCard(1)
                }

                modeOptionCard(
                    title: "经典单开",
                    subtitle: "全屏独享内存",
                    icon: "square.fill",
                    accent: .teal,
                    isSelected: selected == 0
                ) {
                    selectLaunchCard(0)
                }
            }
        }
    }

    private func modeOptionCard(
        title: String,
        subtitle: String,
        icon: String,
        accent: Color,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(isSelected ? accent : accent.opacity(0.12))
                        .frame(width: 38, height: 38)
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(isSelected ? .white : accent)
                }

                VStack(spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(isSelected ? accent : .primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(isSelected ? accent.opacity(0.10) : Color(UIColor.tertiarySystemGroupedBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(isSelected ? accent : Color.primary.opacity(0.06), lineWidth: isSelected ? 1.6 : 0.6)
            )
            .overlay(alignment: .topTrailing) {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(accent)
                        .padding(6)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var launchModeFooterDescription: String {
        switch selectedLaunchCardIndex {
        case 0:
            return "经典单开：沙盒应用接管整个主进程，独享最大系统内存，兼容性最高。"
        case 2:
            if multitaskManager.supportsNativeWindowMode {
                return "原生卡片：每个应用以独立系统窗口运行，底部上滑直接在系统后台自由切换或单独上滑关闭。"
            } else {
                return "多任务全屏：以无边框全屏运行多个沙盒应用，通过侧边边缘手势快速切换。"
            }
        default:
            return "虚拟浮窗：沙盒应用以自由悬浮小窗运行，支持同屏多开、自由缩放与系统画中画。"
        }
    }

    // MARK: - 诊断详情弹窗

    private var diagnosisDetailSheet: some View {
        NavigationStack {
            List {
                let d = multitaskManager.multitaskDiagnosis
                Section("核心标识符比对") {
                    LabeledContent("宿主 Bundle ID", value: d.hostBundleID.isEmpty ? "未获取" : d.hostBundleID)
                    LabeledContent("插件 Bundle ID", value: d.extensionBundleID.isEmpty ? "未嵌入" : d.extensionBundleID)
                    LabeledContent("前缀对齐判定", value: d.isAligned ? "严格匹配" : "不一致")
                }

                Section("组件物理状态") {
                    LabeledContent("扩展包路径", value: d.extensionPath.isEmpty ? "未找到" : (d.extensionPath as NSString).lastPathComponent)
                    LabeledContent("可执行二进制", value: d.executableExists ? "存在" : "缺失")
                    if d.executableExists {
                        LabeledContent("执行权限", value: d.executablePermissions)
                    }
                    LabeledContent("描述文件", value: d.hasProvision ? "已嵌入" : "无独立描述文件")
                }

                if let err = d.errorDescription {
                    Section("诊断建议") {
                        Text(err)
                            .font(.system(size: 13))
                            .foregroundColor(.orange)
                    }
                }
            }
            .navigationTitle("多任务运行诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") {
                        showingDiagnosisDetail = false
                    }
                }
            }
        }
    }

    // MARK: - 统一精巧组件辅助

    private func settingsIconBadge(systemName: String, colors: [Color]) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: colors,
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 28, height: 28)
            Image(systemName: systemName)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(.white)
        }
    }

    private func settingsRowLabel(_ title: String, systemName: String, colors: [Color]) -> some View {
        HStack(spacing: 12) {
            settingsIconBadge(systemName: systemName, colors: colors)
            Text(title)
                .font(.system(size: 15))
                .foregroundColor(.primary)
        }
    }

    private func technicalDetailRow(title: String, value: String, isWarning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(isWarning ? .orange : .primary.opacity(0.85))
                .textSelection(.enabled)
        }
    }

    private func sessionStatusLabel(_ session: GnoixMultitaskSession) -> String {
        if session.isInPiP { return "画中画" }
        if isActiveNativeCardMode { return "原生窗口" }
        if session.isMinimized { return "已最小化" }
        return session.isMaximized ? "全屏" : "浮窗"
    }
}
