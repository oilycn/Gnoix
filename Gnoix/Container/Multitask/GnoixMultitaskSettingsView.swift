//
//  GnoixMultitaskSettingsView.swift
//  Gnoix
//
//  多任务与沙盒设置界面（分层精简版：首屏仅保留状态、启动模式与 3 个常用二级入口）
//

import SwiftUI
import UniformTypeIdentifiers

// MARK: - 共享图标与行标签组件

fileprivate struct MultitaskSettingsIconBadge: View {
    let systemName: String
    let colors: [Color]

    var body: some View {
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
}

fileprivate func multitaskRowLabel(_ title: String, systemName: String, colors: [Color]) -> some View {
    HStack(spacing: 12) {
        MultitaskSettingsIconBadge(systemName: systemName, colors: colors)
        Text(title)
            .font(.system(size: 15))
            .foregroundColor(.primary)
    }
}

fileprivate func multitaskSummaryRow(
    title: String,
    subtitle: String,
    badge: String,
    badgeTint: Color = .secondary,
    systemName: String,
    colors: [Color]
) -> some View {
    HStack(spacing: 12) {
        MultitaskSettingsIconBadge(systemName: systemName, colors: colors)
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.primary)
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        Spacer(minLength: 6)
        Text(badge)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundColor(badgeTint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background((badgeTint == .secondary ? Color(UIColor.tertiarySystemFill) : badgeTint.opacity(0.12)))
            .clipShape(Capsule())
    }
    .padding(.vertical, 2)
}

public struct GnoixMultitaskSettingsView: View {
    @ObservedObject private var multitaskManager = GnoixMultitaskManager.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showingResetAlert = false
    @State private var showingDiagnosisDetail = false
    @State private var showingCertDiagnosis = false
    @State private var singleTaskJITScriptBadge: String = GnoixContainerManager.singleTaskJITScriptMode.shortBadge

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
                        .navigationTitle("沙盒与多任务")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .navigationBarTrailing) {
                                Button("完成") {
                                    dismiss()
                                }
                                .fontWeight(.semibold)
                            }
                        }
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

    private var behaviorSummaryText: String {
        if !multitaskManager.defaultKeepAliveInBackground {
            return "已关闭保活"
        }
        let mins = multitaskManager.keepAliveTimeoutMinutes
        return mins == 0 ? "持续保活" : "保活 \(mins) 分钟"
    }

    // MARK: - 精简后主体列表（4 组核心布局）

    private var settingsList: some View {
        List {
            // 0. 顶部状态仪表盘（2 列精致状态卡）
            Section {
                topStatusDashboard
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
            }

            // 1. 启动模式（三格视觉模式卡片 + 最核心 1~2 项）
            Section {
                launchModeSelectorCards
                    .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))

                if multitaskManager.preferMultitaskLaunch && !isActiveNativeCardMode {
                    if multitaskManager.supportsNativeWindowMode {
                        HStack {
                            MultitaskSettingsIconBadge(systemName: "rectangle.expand.vertical", colors: [.blue, .cyan])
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
                        multitaskRowLabel("画面缩放", systemName: "aspectratio", colors: [.purple, .indigo])
                    }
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
                            MultitaskSettingsIconBadge(systemName: "xmark.circle.fill", colors: [.red, .pink])
                            Text("结束全部运行中进程 (\(multitaskManager.sessions.count))")
                                .font(.system(size: 15, weight: .medium))
                        }
                    }
                } header: {
                    Text("运行中任务")
                }
            }

            // 3. 常用配置（3 个清晰二级入口）
            Section {
                NavigationLink {
                    MultitaskBehaviorSettingsView()
                } label: {
                    multitaskSummaryRow(
                        title: "后台与窗口体验",
                        subtitle: "保活时长、自动重启、画中画与控制栏",
                        badge: behaviorSummaryText,
                        badgeTint: multitaskManager.defaultKeepAliveInBackground ? .green : .secondary,
                        systemName: "bolt.fill",
                        colors: [.green, .mint]
                    )
                }

                NavigationLink {
                    MultitaskSidebarSettingsView()
                } label: {
                    multitaskSummaryRow(
                        title: "界面与侧边栏",
                        subtitle: "多任务切换形式、快捷栏与组件替换",
                        badge: multitaskManager.switcherForm.shortTitle,
                        badgeTint: .blue,
                        systemName: "rectangle.3.group.fill",
                        colors: [.blue, .indigo]
                    )
                }

                NavigationLink {
                    MultitaskPluginAndBackupView()
                } label: {
                    let sharedCount = containerManager.getSharedTweaks().count
                    multitaskSummaryRow(
                        title: "沙盒插件与备份",
                        subtitle: "公共沙盒插件库、数据导入导出与迁移",
                        badge: sharedCount == 0 ? "导入与导出" : "\(sharedCount) 个插件",
                        badgeTint: sharedCount == 0 ? .secondary : .orange,
                        systemName: "tray.full.fill",
                        colors: [.indigo, .purple]
                    )
                }
            } header: {
                Text("常用配置")
            }

            // 4. 高级与重置
            Section {
                NavigationLink {
                    SingleTaskJITScriptSettingsView()
                } label: {
                    multitaskSummaryRow(
                        title: "单开 JIT 启动脚本",
                        subtitle: "自定义移交 StikDebug 的 JS 调试脚本",
                        badge: singleTaskJITScriptBadge,
                        badgeTint: GnoixContainerManager.singleTaskJITScriptMode == .builtIn ? .secondary : .orange,
                        systemName: "terminal.fill",
                        colors: [.orange, .pink]
                    )
                }
                .onAppear {
                    singleTaskJITScriptBadge = GnoixContainerManager.singleTaskJITScriptMode.shortBadge
                }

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
            } header: {
                Text("高级与重置")
            }
        }
        .listStyle(.insetGrouped)
        .alert("恢复默认设置", isPresented: $showingResetAlert) {
            Button("取消", role: .cancel) {}
            Button("确定重置", role: .destructive) {
                multitaskManager.resetMultitaskSettings()
            }
        } message: {
            Text("将重置所有多任务窗口、后台保活与侧边栏设置。")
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

    private func sessionStatusLabel(_ session: GnoixMultitaskSession) -> String {
        if session.isInPiP { return "画中画" }
        if isActiveNativeCardMode { return "原生窗口" }
        if session.isMinimized { return "已最小化" }
        return session.isMaximized ? "全屏" : "浮窗"
    }
}

// MARK: - 二级子页 1：后台与窗口体验

struct MultitaskBehaviorSettingsView: View {
    @ObservedObject private var multitaskManager = GnoixMultitaskManager.shared

    private var isActiveNativeCardMode: Bool {
        multitaskManager.preferMultitaskLaunch
            && multitaskManager.supportsNativeWindowMode
            && multitaskManager.multitaskMode == .nativeWindow
    }

    var body: some View {
        List {
            Section {
                Toggle(isOn: $multitaskManager.defaultKeepAliveInBackground) {
                    multitaskRowLabel("后台保活防冻结", systemName: "bolt.fill", colors: [.green, .mint])
                }
                .tint(.green)

                if multitaskManager.defaultKeepAliveInBackground {
                    Picker(selection: $multitaskManager.keepAliveTimeoutMinutes) {
                        Text("15 分钟").tag(15)
                        Text("30 分钟（推荐）").tag(30)
                        Text("60 分钟").tag(60)
                        Text("永久不关闭").tag(0)
                    } label: {
                        multitaskRowLabel("保活定时关闭", systemName: "timer", colors: [.teal, .green])
                    }
                }

                Toggle(isOn: $multitaskManager.autoRestartAfterBackgroundTermination) {
                    multitaskRowLabel("后台回收自动重启", systemName: "arrow.triangle.2.circlepath", colors: [.blue, .cyan])
                }
                .tint(.blue)

                Toggle(isOn: $multitaskManager.autoRelaunchOnCrash) {
                    multitaskRowLabel("意外闪退自动重连", systemName: "arrow.clockwise", colors: [.orange, .yellow])
                }
                .tint(.orange)
            } header: {
                Text("后台运行")
            } footer: {
                Text("开启「保活定时关闭」可在短时切出时保持多任务存活，超时后自动释放省电；开启「后台回收自动重启」后，即便子进程在后台被系统回收，返回前台时也会自动无感重新拉起。")
            }

            Section {
                Toggle(isOn: $multitaskManager.hideStatusBarInFullscreen) {
                    multitaskRowLabel("全屏隐藏状态栏", systemName: "eye.slash.fill", colors: [.indigo, .blue])
                }
                .tint(.blue)

                if !isActiveNativeCardMode {
                    Toggle(isOn: $multitaskManager.autoEndPiP) {
                        multitaskRowLabel("返回前台自动结束画中画", systemName: "pip.exit", colors: [.blue, .purple])
                    }
                    .tint(.blue)

                    if multitaskManager.preferMultitaskLaunch {
                        Toggle(isOn: $multitaskManager.bottomWindowBar) {
                            multitaskRowLabel("底部窗口控制栏", systemName: "dock.rectangle", colors: [.blue, .indigo])
                        }
                        .tint(.blue)

                        Toggle(isOn: $multitaskManager.onlyOneAppOnStage) {
                            multitaskRowLabel("台前单窗口聚焦", systemName: "rectangle.inset.filled", colors: [.teal, .blue])
                        }
                        .tint(.blue)
                    }
                }
            } header: {
                Text("显示与窗口")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("后台与窗口体验")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 二级子页 2：界面与侧边栏

struct MultitaskSidebarSettingsView: View {
    @ObservedObject private var multitaskManager = GnoixMultitaskManager.shared
    @ObservedObject private var switcherPluginManager = GnoixSwitcherPluginManager.shared

    @State private var showAdvancedComponent: Bool = false
    @State private var pluginStatusMessage: String?
    @State private var isImportingPlugin = false

    private var isActiveNativeCardMode: Bool {
        multitaskManager.preferMultitaskLaunch
            && multitaskManager.supportsNativeWindowMode
            && multitaskManager.multitaskMode == .nativeWindow
    }

    var body: some View {
        List {
            Section {
                HStack {
                    MultitaskSettingsIconBadge(systemName: "rectangle.3.group.fill", colors: [.blue, .indigo])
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

            Section {
                Toggle(isOn: $switcherPluginManager.usePluginSidebar) {
                    multitaskRowLabel("使用可替换侧边栏组件", systemName: "sidebar.right", colors: [.teal, .blue])
                }
                .tint(.blue)

                Toggle(isOn: $multitaskManager.enableSingleTaskQuickSwitcher) {
                    multitaskRowLabel("单任务侧边快捷切换栏", systemName: "arrow.left.arrow.right", colors: [.blue, .teal])
                }
                .tint(.blue)

                if switcherPluginManager.usePluginSidebar || multitaskManager.enableSingleTaskQuickSwitcher {
                    Button {
                        if !switcherPluginManager.openPluginSettingsIfSupported() {
                            pluginStatusMessage = "当前自定义侧边栏组件未提供内置设置页，请在组件内或重启后调整。"
                        }
                    } label: {
                        HStack {
                            multitaskRowLabel("液态边框与网格设置（组件内置）", systemName: "slider.horizontal.3", colors: [.purple, .indigo])
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            } header: {
                Text("侧边栏体验")
            }

            if !switcherPluginManager.usePluginSidebar && !isActiveNativeCardMode {
                Section {
                    HStack {
                        MultitaskSettingsIconBadge(systemName: "sidebar.right", colors: [.indigo, .purple])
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

                    HStack {
                        MultitaskSettingsIconBadge(systemName: "hand.raised.fill", colors: [.orange, .pink])
                        Text("呼出防误触")
                        Spacer()
                        Picker("呼出防误触", selection: $multitaskManager.sidebarTriggerGuard) {
                            ForEach(GnoixSidebarTriggerGuard.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                    }

                    if multitaskManager.sidebarStyle == .floatingBead {
                        HStack {
                            MultitaskSettingsIconBadge(systemName: "sparkles", colors: [.cyan, .indigo])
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
                                multitaskRowLabel("液态边框透明度", systemName: "circle.lefthalf.filled", colors: [.gray, .secondary])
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
                        multitaskRowLabel("全屏自动折叠侧边栏", systemName: "arrow.down.right.and.arrow.up.left", colors: [.blue, .cyan])
                    }
                    .tint(.blue)

                    if multitaskManager.sidebarStyle == .floatingBead {
                        Toggle(isOn: $multitaskManager.defaultDockCollapsed) {
                            multitaskRowLabel("启动默认折叠侧边栏", systemName: "rectangle.on.rectangle", colors: [.purple, .pink])
                        }
                        .tint(.blue)

                        Toggle(isOn: $multitaskManager.rememberDockPosition) {
                            multitaskRowLabel("记住悬浮停靠位置", systemName: "pin.fill", colors: [.orange, .red])
                        }
                        .tint(.blue)
                    }
                } header: {
                    Text("原生侧边栏（回退模式）")
                } footer: {
                    Text(multitaskManager.sidebarTriggerGuard.detail)
                }
            }

            if switcherPluginManager.usePluginSidebar || multitaskManager.enableSingleTaskQuickSwitcher {
                Section {
                    DisclosureGroup(isExpanded: $showAdvancedComponent) {
                        HStack {
                            multitaskRowLabel("当前侧边栏组件", systemName: "sparkle", colors: [.cyan, .blue])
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
                                multitaskRowLabel(isImportingPlugin ? "正在导入组件…" : "导入 / 替换侧边栏组件 (.dylib)", systemName: "square.and.arrow.down.fill", colors: [.blue, .indigo])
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
                                multitaskRowLabel("恢复内置 LCSwitcher 组件", systemName: "arrow.counterclockwise", colors: [.orange, .red])
                            }
                        }

                        if let pluginStatusMessage {
                            Text(pluginStatusMessage)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.vertical, 2)
                        }
                    } label: {
                        multitaskRowLabel("高级：替换宿主侧边栏组件", systemName: "wrench.and.screwdriver.fill", colors: [.gray, .secondary])
                    }
                } footer: {
                    Text("默认使用内置 LCSwitcher.dylib；请勿在此导入为沙盒应用准备的 tweak 插件，否则可能影响宿主启动。")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("界面与侧边栏")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 二级子页 3：沙盒插件与备份

struct MultitaskPluginAndBackupView: View {
    @ObservedObject private var containerManager = GnoixContainerManager.shared

    @State private var showingExportNameAlert = false
    @State private var showingMigrationGuide = false
    @State private var showIdentityTechnicalDetails = false
    @State private var exportFileNameInput = ""
    @State private var migrationMessage: String?
    @State private var isMigrating = false

    var body: some View {
        List {
            Section {
                NavigationLink {
                    ContainerSharedTweakManagerView()
                } label: {
                    let sharedCount = containerManager.getSharedTweaks().count
                    multitaskSummaryRow(
                        title: "公共沙盒插件库",
                        subtitle: "注入沙盒应用 · 按应用勾选启用",
                        badge: sharedCount == 0 ? "未添加" : "\(sharedCount) 个",
                        badgeTint: sharedCount == 0 ? .secondary : .orange,
                        systemName: "tray.full.fill",
                        colors: [.indigo, .purple]
                    )
                }
            } header: {
                Text("沙盒插件")
            } footer: {
                Text("沙盒插件只注入到沙盒应用内部，重启目标应用生效。扩展 Gnoix 自身的 .gnoixplugin 请在宿主「设置 → Gnoix 插件」中管理。")
            }

            Section {
                Button {
                    promptExportBackup()
                } label: {
                    HStack {
                        multitaskRowLabel(isMigrating ? "正在打包备份…" : "导出当前实例备份", systemName: "square.and.arrow.up.fill", colors: [.blue, .cyan])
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
                    multitaskRowLabel("从文件导入备份 (.zip)", systemName: "tray.and.arrow.down.fill", colors: [.green, .teal])
                }
                .disabled(isMigrating)

                Button {
                    showingMigrationGuide = true
                } label: {
                    multitaskRowLabel("宿主 ID 规范化迁移引导", systemName: "arrow.triangle.2.circlepath", colors: [.indigo, .purple])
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
                    multitaskRowLabel("实例标识与权限详情", systemName: "info.circle.fill", colors: [.gray, .secondary])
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
        }
        .listStyle(.insetGrouped)
        .navigationTitle("沙盒插件与备份")
        .navigationBarTitleDisplayMode(.inline)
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
    }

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
}

/// 沙盒设置 -> 单开 JIT 启动脚本自定义页面（用于 iOS 26+ 单开移交 StikDebug 时指定调试脚本）
struct SingleTaskJITScriptSettingsView: View {
    @State private var mode: GnoixContainerManager.SingleTaskJITScriptMode = GnoixContainerManager.singleTaskJITScriptMode
    @State private var scriptName: String = GnoixContainerManager.singleTaskJITScriptName
    @State private var customScriptText: String = GnoixContainerManager.singleTaskJITCustomScriptText
    @State private var statusNotice: String?

    var body: some View {
        List {
            Section {
                Picker("脚本来源", selection: $mode) {
                    ForEach(GnoixContainerManager.SingleTaskJITScriptMode.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                .onChange(of: mode) { newMode in
                    GnoixContainerManager.singleTaskJITScriptMode = newMode
                    statusNotice = "已切换为「\(newMode.title)」"
                }
            } header: {
                Text("脚本来源模式")
            } footer: {
                Text("仅在 iOS 26+ 单开模式通过 StikDebug 激活 JIT 时生效；多任务模式始终由 Gnoix 内置 TXM 调试器接管。")
            }

            if mode == .builtIn {
                Section {
                    HStack {
                        Text("当前版本")
                            .foregroundColor(.primary)
                        Spacer()
                        Text("优化版 universal.js（vCont 多线程透传）")
                            .font(.system(size: 12.5))
                            .foregroundColor(.secondary)
                    }

                    Button {
                        customScriptText = GnoixContainerManager.builtInUniversalJITScriptText
                        GnoixContainerManager.singleTaskJITCustomScriptText = customScriptText
                        mode = .customContent
                        GnoixContainerManager.singleTaskJITScriptMode = .customContent
                        statusNotice = "已将内置脚本复制至自定义编辑器，可直接修改"
                    } label: {
                        Label("复制内置脚本并进入自定义编辑", systemImage: "doc.on.doc")
                    }
                } header: {
                    Text("内置脚本说明")
                } footer: {
                    Text("内置脚本已优化多线程信号处理（使用 vCont;C<sig>:<tid>;c 直通非陷阱信号），避免 Unity / 模拟器类应用在单开 StikDebug 下卡死。")
                }
            }

            if mode == .scriptName {
                Section {
                    TextField("例如：universal.js", text: $scriptName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(size: 14, design: .monospaced))
                        .onChange(of: scriptName) { newValue in
                            GnoixContainerManager.singleTaskJITScriptName = newValue
                        }
                } header: {
                    Text("StikDebug 本地脚本文件名")
                } footer: {
                    Text("将通过 script-name 参数通知 StikDebug 直接加载其本地 scripts 目录中对应名称的脚本，不再下发内置 script-data。")
                }
            }

            if mode == .customContent {
                Section {
                    TextEditor(text: $customScriptText)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 240)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: customScriptText) { newValue in
                            GnoixContainerManager.singleTaskJITCustomScriptText = newValue
                        }

                    HStack {
                        Text("脚本大小")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                        Spacer()
                        let byteCount = customScriptText.utf8.count
                        Text(byteCount == 0 ? "为空（启动时自动回退内置脚本）" : "\(byteCount) 字节")
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundColor(byteCount == 0 ? .orange : .secondary)
                    }

                    Button {
                        let jsType = UTType(filenameExtension: "js") ?? .plainText
                        DocumentPickerHelper.pickDocument(contentTypes: [jsType, .plainText, .data], asCopy: true) { url in
                            let access = url.startAccessingSecurityScopedResource()
                            defer { if access { url.stopAccessingSecurityScopedResource() } }
                            if let content = try? String(contentsOf: url, encoding: .utf8), !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                customScriptText = content
                                GnoixContainerManager.singleTaskJITCustomScriptText = content
                                statusNotice = "✅ 已导入脚本：\(url.lastPathComponent)（\(content.utf8.count) 字节）"
                            } else {
                                statusNotice = "⚠️ 无法读取该文件或内容为空（请确认 UTF-8 编码的 .js 文件）"
                            }
                        } onCancel: {}
                    } label: {
                        Label("从文件导入 (.js)", systemImage: "square.and.arrow.down")
                    }

                    Button {
                        customScriptText = GnoixContainerManager.builtInUniversalJITScriptText
                        GnoixContainerManager.singleTaskJITCustomScriptText = customScriptText
                        statusNotice = "已填入内置脚本作为编辑模板"
                    } label: {
                        Label("填入内置脚本作为模板", systemImage: "doc.text")
                    }
                } header: {
                    Text("自定义 JS 脚本内容")
                } footer: {
                    Text("启动单开 JIT 时会自动将此处脚本进行 Base64 编码，通过 script-data 参数直接传递给 StikDebug 执行。")
                }
            }

            if let statusNotice {
                Section {
                    Text(statusNotice)
                        .font(.system(size: 12.5))
                        .foregroundColor(.secondary)
                }
            }

            if mode != .builtIn || !customScriptText.isEmpty || scriptName != "universal.js" {
                Section {
                    Button(role: .destructive) {
                        GnoixContainerManager.resetSingleTaskJITScriptToDefault()
                        mode = .builtIn
                        scriptName = "universal.js"
                        customScriptText = ""
                        statusNotice = "已恢复为内置默认优化脚本"
                    } label: {
                        Label("恢复内置默认脚本", systemImage: "arrow.counterclockwise")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("单开 JIT 启动脚本")
        .navigationBarTitleDisplayMode(.inline)
    }
}
