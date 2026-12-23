import SwiftUI
import NetworkExtension
import UIKit
import UniformTypeIdentifiers

/// Gnoix 内置网络代理（VPN）主控台。
///
/// 设计：无标题、圆环电源为视觉中心，状态由圆环颜色与弧端绿点表达；
/// 瓷白 / 深墨同一套布局跟随系统主题。即使当前签名不具备 VPN entitlement，
/// 也允许提前管理订阅、节点与分流规则，圆环禁用并给出原因小字。
public struct ProxyHomeView: View {
    @Environment(\.presentationMode) private var presentationMode
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var manager = ProxyVPNManager.shared
    @ObservedObject private var eligibility = ProxyVPNEligibility.shared
    @ObservedObject private var extensionManager = ProxyVPNExtensionManager.shared

    private let showsCloseButton: Bool

    @State private var showingQuickImportSheet = false
    @State private var showingAddNodeSheet = false
    @State private var clipboardToastMessage: String?
    @State private var entitlementExpanded = false
    @State private var networkExpanded = false
    @State private var statusPulse = false
    @State private var ringSpin = false
    @State private var extensionInstallAlertMessage: String?
    @State private var showingExtensionInstallAlert = false
    @Namespace private var modePillNS
    @Environment(\.scenePhase) private var scenePhase

    public init(showsCloseButton: Bool = false) {
        self.showsCloseButton = showsCloseButton
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                topBar

                powerRingSection

                nodeInfoSection

                if showsVPNExtensionInstallCard {
                    vpnExtensionInstallCard
                } else if showsVPNExtensionUpdateStatusCard {
                    vpnExtensionUpdateStatusCard
                }

                modeSegmentedControl

                mainListCard

                Text(footerInfoLine)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, showsCloseButton ? 36 : 100)
        }
        .gnoixAmbientBackground()
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                if let banner = activeSuccessBanner {
                    toastCard(text: banner, icon: "checkmark.circle.fill", tint: .green) {
                        dismissBanner(banner)
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let err = activeErrorBanner {
                    toastCard(text: err, icon: "exclamationmark.triangle.fill", tint: .orange) {
                        dismissBanner(err)
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .animation(GnoixDS.select, value: activeSuccessBanner)
            .animation(GnoixDS.select, value: activeErrorBanner)
        }
        .task(id: activeSuccessBanner) {
            guard let banner = activeSuccessBanner else { return }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            dismissBanner(banner)
        }
        .navigationTitle("")
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showingQuickImportSheet) {
            ProxyQuickImportSheet()
        }
        .sheet(isPresented: $showingAddNodeSheet) {
            ProxyNodeEditorView()
        }
        .alert("VPN 扩展组件", isPresented: $showingExtensionInstallAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text(extensionInstallAlertMessage ?? "操作未完成，请稍后重试。")
        }
        .onAppear {
            eligibility.refresh()
            manager.refreshVPNStatus()
            manager.beginLiveTelemetryMonitoring()
            statusPulse = true
            ringSpin = true
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                eligibility.refresh(force: true)
                manager.refreshVPNStatus()
            }
        }
        .onDisappear {
            manager.endLiveTelemetryMonitoring()
        }
    }

    // MARK: - 顶部小圆按钮（无标题）

    private var topBar: some View {
        HStack {
            if showsCloseButton {
                Button {
                    presentationMode.wrappedValue.dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(GnoixDS.cardSurface))
                        .overlay(Circle().strokeBorder(GnoixDS.cardBorder, lineWidth: 0.6))
                }
                .buttonStyle(GnoixPressButtonStyle())
                .accessibilityLabel("关闭")
            } else {
                Color.clear.frame(width: 36, height: 36)
            }

            Spacer()

            Menu {
                Button {
                    showingQuickImportSheet = true
                } label: {
                    Label("导入节点或订阅", systemImage: "square.and.arrow.down")
                }
                Button {
                    pasteFromClipboardQuickly()
                } label: {
                    Label("粘贴节点", systemImage: "doc.on.clipboard")
                }
                Button {
                    showingAddNodeSheet = true
                } label: {
                    Label("手动添加节点", systemImage: "server.rack")
                }
                if eligibility.hostHasVPNEntitlement {
                    Divider()
                    Button {
                        runDownloadAndInstallVPNExtension()
                    } label: {
                        Label(
                            eligibility.extensionPresent ? "更新 VPN 扩展组件" : "下载安装 VPN 扩展组件",
                            systemImage: eligibility.extensionPresent ? "arrow.triangle.2.circlepath" : "arrow.down.circle"
                        )
                    }
                    .disabled(extensionManager.isWorking)

                    Button {
                        pickVPNExtensionPackage()
                    } label: {
                        Label(
                            eligibility.extensionPresent ? "从文件更新 VPN 扩展" : "从文件导入 VPN 扩展",
                            systemImage: "folder.badge.plus"
                        )
                    }
                    .disabled(extensionManager.isWorking)
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.primary)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(GnoixDS.cardSurface))
                    .overlay(Circle().strokeBorder(GnoixDS.cardBorder, lineWidth: 0.6))
            }
            .accessibilityLabel("导入或添加节点")
        }
    }

    // MARK: - 圆环电源（视觉中心，点按启停）

    private var isConnected: Bool { manager.connectionStatus == .connected }
    private var isConnecting: Bool { manager.isBusy || (manager.isEnabled && !isConnected) }

    private var powerRingSection: some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            Task { await manager.setEnabled(!manager.isEnabled) }
        } label: {
            ZStack {
                // 已连接微光晕（呼吸）
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.cyan.opacity(isConnected ? 0.20 : 0.0), Color.clear],
                            center: .center,
                            startRadius: 10,
                            endRadius: 110
                        )
                    )
                    .frame(width: 220, height: 220)
                    .scaleEffect(isConnected && statusPulse ? 1.06 : 0.96)
                    .animation(
                        isConnected
                            ? .easeInOut(duration: 2.2).repeatForever(autoreverses: true)
                            : .easeInOut(duration: 0.3),
                        value: statusPulse
                    )

                // 内圈淡环
                Circle()
                    .stroke(Color.secondary.opacity(colorScheme == .dark ? 0.18 : 0.12), lineWidth: 1)
                    .frame(width: 156, height: 156)

                // 进度弧（连接中旋转 / 已连接渐变 / 未连接灰）
                Circle()
                    .trim(from: 0, to: 0.861)
                    .stroke(
                        AngularGradient(
                            colors: ringArcColors,
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 3.5, lineCap: .round)
                    )
                    .frame(width: 196, height: 196)
                    .rotationEffect(.degrees(isConnecting && ringSpin ? 340 : -20))
                    .animation(
                        isConnecting
                            ? .linear(duration: 1.6).repeatForever(autoreverses: false)
                            : GnoixDS.select,
                        value: ringSpin
                    )
                    .animation(GnoixDS.select, value: isConnected)
                    .shadow(
                        color: isConnected ? Color.cyan.opacity(colorScheme == .dark ? 0.45 : 0.25) : Color.clear,
                        radius: 8
                    )

                // 弧端状态点（已连接绿点呼吸，连接中橙点）
                if isConnected || isConnecting {
                    Circle()
                        .fill(isConnected ? Color.green : Color.orange)
                        .frame(width: 13, height: 13)
                        .overlay(Circle().strokeBorder(Color(UIColor.systemBackground), lineWidth: 2.5))
                        .shadow(color: (isConnected ? Color.green : Color.orange).opacity(0.55), radius: 5)
                        .scaleEffect(statusPulse ? 1.12 : 0.92)
                        .animation(
                            .easeInOut(duration: 1.4).repeatForever(autoreverses: true),
                            value: statusPulse
                        )
                        .offset(x: 69, y: -69)
                }

                // 中心电源图标
                Image(systemName: "power")
                    .font(.system(size: 40, weight: .light))
                    .foregroundColor(ringIconColor)
                    .animation(GnoixDS.select, value: isConnected)

                // 不可用锁标
                if !eligibility.isAvailable {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(GnoixDS.cardSurface))
                        .overlay(Circle().strokeBorder(GnoixDS.cardBorder, lineWidth: 0.6))
                        .offset(y: 92)
                }
            }
            .frame(width: 220, height: 220)
            .contentShape(Circle())
        }
        .buttonStyle(GnoixPressButtonStyle())
        .disabled(!canToggleTunnel)
        .accessibilityLabel(manager.isEnabled ? "断开连接" : "启动代理")
        .padding(.top, 6)
    }

    private var ringArcColors: [Color] {
        if !eligibility.isAvailable {
            return [Color.secondary.opacity(0.35), Color.secondary.opacity(0.35)]
        }
        if isConnected || isConnecting {
            return [.blue, .cyan, .blue]
        }
        return [Color.secondary.opacity(0.30), Color.secondary.opacity(0.18)]
    }

    private var ringIconColor: Color {
        if !eligibility.isAvailable { return .secondary }
        if isConnected { return .blue }
        if isConnecting { return .orange }
        return .secondary
    }

    // MARK: - 可选 VPN 扩展组件安装

    private var showsVPNExtensionInstallCard: Bool {
        !eligibility.extensionPresent && eligibility.hostHasVPNEntitlement
    }

    private var showsVPNExtensionUpdateStatusCard: Bool {
        !showsVPNExtensionInstallCard && (
            extensionManager.isWorking
            || !(extensionManager.statusMessage ?? "").isEmpty
            || !(extensionManager.lastError ?? "").isEmpty
        )
    }

    private var footerInfoLine: String {
        let base = "内核：sing-box v1.13.21 · 通道存储：\(eligibility.storageMode.summaryText)"
        if let extVer = extensionManager.installedExtensionVersionText {
            return "\(base) · 扩展：\(extVer)"
        }
        return base
    }

    private var vpnExtensionUpdateStatusCard: some View {
        HStack(alignment: .top, spacing: 10) {
            if extensionManager.isWorking {
                ProgressView()
                    .controlSize(.small)
                    .padding(.top, 2)
            } else if let err = extensionManager.lastError, !err.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.orange)
                    .padding(.top, 1)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.green)
                    .padding(.top, 1)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(extensionManager.isWorking ? "正在更新 VPN 扩展组件" : "VPN 扩展组件")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                if let status = extensionManager.statusMessage, !status.isEmpty {
                    Text(status)
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let err = extensionManager.lastError, !err.isEmpty {
                    Text(err)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 4)

            if !extensionManager.isWorking {
                Button {
                    extensionManager.clearFeedback()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                        .padding(6)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .gnoixCard(radius: 16, accentBorder: Color.blue.opacity(0.16), tintWash: .blue)
    }

    private func runDownloadAndInstallVPNExtension() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task {
            let result = await extensionManager.downloadAndInstall()
            eligibility.refresh(force: true)
            if !result.success {
                extensionInstallAlertMessage = result.message
                showingExtensionInstallAlert = true
            }
        }
    }

    private var vpnExtensionInstallCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 11) {
                GnoixSoftIconBadge(icon: "puzzlepiece.extension.fill", colors: [.blue, .indigo], size: 36, iconSize: 16, cornerRadius: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text("安装 VPN 扩展组件")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.primary)
                    Text("按需下载组件（约 11 MB）")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                }
            }

            Text("下载后自动重签安装，完成后重新打开即可使用。")
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let status = extensionManager.statusMessage, !status.isEmpty {
                HStack(spacing: 8) {
                    if extensionManager.isWorking {
                        ProgressView().controlSize(.small)
                    }
                    Text(status)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let err = extensionManager.lastError, !err.isEmpty {
                Text(err)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    runDownloadAndInstallVPNExtension()
                } label: {
                    Label(extensionManager.isWorking ? "处理中..." : "下载并安装", systemImage: "arrow.down.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundColor(.white)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(extensionManager.isWorking ? Color.gray.opacity(0.45) : Color.blue)
                        )
                }
                .buttonStyle(GnoixPressButtonStyle())
                .disabled(extensionManager.isWorking)

                Button {
                    pickVPNExtensionPackage()
                } label: {
                    Label("从文件导入", systemImage: "folder.badge.plus")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundColor(.blue)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(Color.blue.opacity(0.10))
                        )
                }
                .buttonStyle(GnoixPressButtonStyle())
                .disabled(extensionManager.isWorking)
            }

            Text("需已导入含 VPN 权限的 P12 证书。")
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .gnoixCard(radius: 18, accentBorder: Color.blue.opacity(0.18), tintWash: .blue)
    }

    private func pickVPNExtensionPackage() {
        var types: [UTType] = []
        if let custom = UTType(filenameExtension: "gnoixvpnext") { types.append(custom) }
        if let appex = UTType(filenameExtension: "appex") { types.append(appex) }
        types.append(.zip)
        types.append(.data)
        DocumentPickerHelper.pickDocument(contentTypes: types, asCopy: true) { url in
            Task { @MainActor in
                let result = await extensionManager.importPackage(from: url)
                eligibility.refresh(force: true)
                if !result.success {
                    extensionInstallAlertMessage = result.message
                    showingExtensionInstallAlert = true
                }
            }
        }
    }

    // MARK: - 节点信息行

    private var nodeInfoSection: some View {
        VStack(spacing: 5) {
            Text(nodeDisplayName)
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(.primary)
                .lineLimit(1)

            if let detail = nodeDetailLine {
                detail
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            if !eligibility.isAvailable {
                Button {
                    withAnimation(GnoixDS.select) { entitlementExpanded.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.orange)
                        Text(eligibility.unavailableReason ?? "当前签名暂不支持开启网络代理")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .lineLimit(entitlementExpanded ? nil : 1)
                        if eligibility.detailHint != nil {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                                .rotationEffect(.degrees(entitlementExpanded ? 180 : 0))
                        }
                    }
                }
                .buttonStyle(GnoixPressButtonStyle())

                if entitlementExpanded, let hint = eligibility.detailHint {
                    Text(hint)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            } else if manager.selectedNode == nil
                        && manager.settings.mode != .direct
                        && manager.settings.mode != .loopback {
                HStack(spacing: 10) {
                    Button("粘贴节点") { pasteFromClipboardQuickly() }
                    Button("添加订阅") { showingQuickImportSheet = true }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.blue)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var nodeDisplayName: String {
        if manager.settings.mode == .loopback { return "本地回环" }
        if manager.settings.mode == .direct { return "直连" }
        if let node = manager.selectedNode { return node.name }
        return "未选择节点"
    }

    /// 协议 · 延迟 · 运行时长。Manager 无上下行速率数据，不编造流量数字。
    private var nodeDetailLine: Text? {
        var parts: [Text] = []
        if manager.settings.mode == .loopback {
            parts.append(Text("自签 / 多开 / JIT"))
        } else if manager.settings.mode == .direct {
            parts.append(Text("全部直连"))
        } else if let node = manager.selectedNode {
            parts.append(Text(node.protocolSummaryTag))
            if let ms = heroLatencyMs {
                let isURLDelay = (manager.selectedNode?.lastURLTestLatencyMs != nil)
                parts.append(Text("\(ms) ms").foregroundColor(latencyColor(ms, isURLDelay: isURLDelay)))
            }
        }
        if isConnected, let started = manager.liveSnapshot?.startedAt {
            parts.append(Text("已运行 \(started, style: .relative)"))
        }
        guard !parts.isEmpty else { return nil }
        return parts.dropFirst().reduce(parts[0]) { $0 + Text(" · ") + $1 }
    }

    private var heroLatencyMs: Int? {
        guard manager.settings.mode != .loopback, manager.settings.mode != .direct else { return nil }
        return manager.selectedNode?.lastURLTestLatencyMs ?? manager.selectedNode?.lastLatencyMs
    }

    // MARK: - 模式分段控件（选中段浮起）

    private var modeSegmentedControl: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                ForEach(ProxyMode.allCases) { mode in
                    let isSelected = manager.settings.mode == mode
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(GnoixDS.select) {
                            manager.setMode(mode)
                        }
                    } label: {
                        Text(mode.title)
                            .font(.system(size: 14.5, weight: isSelected ? .semibold : .medium))
                            .foregroundColor(isSelected ? .primary : .secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background {
                                if isSelected {
                                    RoundedRectangle(cornerRadius: GnoixDS.controlRadius - 2, style: .continuous)
                                        .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color.white)
                                        .shadow(
                                            color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08),
                                            radius: 4, x: 0, y: 1
                                        )
                                        .matchedGeometryEffect(id: "proxyModePill", in: modePillNS)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                }
            }
            .padding(4)
            .background(
                RoundedRectangle(cornerRadius: GnoixDS.controlRadius, style: .continuous)
                    .fill(GnoixDS.elevatedFill)
            )

            Text(modeShortHint)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }

    private var modeShortHint: String {
        switch manager.settings.mode {
        case .rule: return "国内与局域网直连"
        case .global: return "全部流量走代理"
        case .direct: return "全部直连"
        case .loopback: return "仅本地回环"
        }
    }

    private var canToggleTunnel: Bool {
        if manager.isBusy { return false }
        if manager.isEnabled { return true }
        guard eligibility.isAvailable else { return false }
        return manager.settings.mode == .direct || manager.settings.mode == .loopback || manager.selectedNode != nil
    }

    // MARK: - 主列表单卡（五行 + 高级设置展开）

    private var mainListCard: some View {
        VStack(spacing: 0) {
            NavigationLink(destination: ProxyNodeListView()) {
                rowItem(
                    icon: "server.rack",
                    color: .blue,
                    title: "节点列表",
                    subtitle: manager.selectedNode.map { "当前：\($0.name)" } ?? "导入分享链接 / JSON / YAML",
                    trailingBadge: "\(manager.nodes.count)"
                )
            }
            .buttonStyle(GnoixPressButtonStyle())

            GnoixRowDivider(leadingInset: 56)

            NavigationLink(destination: ProxySubscriptionListView()) {
                rowItem(
                    icon: "arrow.triangle.2.circlepath",
                    color: .blue,
                    title: "订阅管理",
                    subtitle: nil,
                    trailingBadge: "\(manager.subscriptions.count)"
                )
            }
            .buttonStyle(GnoixPressButtonStyle())

            GnoixRowDivider(leadingInset: 56)

            NavigationLink(destination: ProxyRuleEditorView()) {
                let enabledCount = manager.rules.filter(\.isEnabled).count
                rowItem(
                    icon: "point.3.connected.trianglepath.dotted",
                    color: .blue,
                    title: "分流规则",
                    subtitle: nil,
                    trailingBadge: enabledCount > 0 ? "\(enabledCount)" : nil
                )
            }
            .buttonStyle(GnoixPressButtonStyle())

            GnoixRowDivider(leadingInset: 56)

            NavigationLink(destination: ProxyLogView()) {
                rowItem(
                    icon: "doc.text.magnifyingglass",
                    color: .blue,
                    title: "运行日志",
                    subtitle: nil,
                    trailingBadge: nil
                )
            }
            .buttonStyle(GnoixPressButtonStyle())

            GnoixRowDivider(leadingInset: 56)

            Button {
                withAnimation(GnoixDS.select) { networkExpanded.toggle() }
            } label: {
                HStack(spacing: 10) {
                    rowLabel(icon: "slider.horizontal.3", color: .blue, title: "高级设置", subtitle: "DNS · 出站 · 路由等")
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                        .rotationEffect(.degrees(networkExpanded ? 180 : 0))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(GnoixPressButtonStyle())

            if networkExpanded {
                advancedSettingsRows
            }
        }
        .gnoixCard(radius: GnoixDS.cardRadius)
    }

    @ViewBuilder
    private var advancedSettingsRows: some View {
        GnoixRowDivider(leadingInset: 56)

        toggleRow(
            icon: "theatermasks",
            color: .blue,
            title: "FakeIP 加速 DNS",
            subtitle: "虚拟网段减少 DNS 延迟",
            isOn: Binding(
                get: { manager.settings.fakeIPEnabled },
                set: { newVal in manager.updateSettings { $0.fakeIPEnabled = newVal } }
            )
        )

        GnoixRowDivider(leadingInset: 56)

        toggleRow(
            icon: "6.circle",
            color: .blue,
            title: "启用 IPv6 隧道",
            subtitle: "网络与节点均支持时开启",
            isOn: Binding(
                get: { manager.settings.ipv6Enabled },
                set: { newVal in manager.updateSettings { $0.ipv6Enabled = newVal } }
            )
        )

        GnoixRowDivider(leadingInset: 56)

        toggleRow(
            icon: "house",
            color: .blue,
            title: "私有网段与局域网直连",
            subtitle: "放行内网与本地调试地址",
            isOn: Binding(
                get: { manager.settings.bypassLANAndPrivate },
                set: { newVal in manager.updateSettings { $0.bypassLANAndPrivate = newVal } }
            )
        )

        GnoixRowDivider(leadingInset: 56)

        toggleRow(
            icon: "map",
            color: .blue,
            title: "国内域名与 IP 直连",
            subtitle: "geosite-cn / geoip-cn 自动分流",
            isOn: Binding(
                get: { manager.settings.domesticDirectEnabled },
                set: { newVal in manager.updateSettings { $0.domesticDirectEnabled = newVal } }
            )
        )

        GnoixRowDivider(leadingInset: 56)

        toggleRow(
            icon: "lock.shield",
            color: .blue,
            title: "断开时清理共享运行配置",
            subtitle: "退出后删除临时配置",
            isOn: Binding(
                get: { manager.settings.clearConfigOnDisconnect },
                set: { newVal in manager.updateSettings { $0.clearConfigOnDisconnect = newVal } }
            )
        )

        GnoixRowDivider(leadingInset: 56)

        HStack {
            rowLabel(
                icon: "globe",
                color: .blue,
                title: "代理 DNS 服务器",
                subtitle: dnsDisplayName(manager.settings.remoteDNS)
            )
            Spacer()
            Menu {
                ForEach(remoteDNSPresets, id: \.1) { title, addr in
                    Button {
                        manager.updateSettings { $0.remoteDNS = addr }
                    } label: {
                        if manager.settings.remoteDNS == addr {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                }
            } label: {
                GnoixMenuValueChip(text: dnsShortName(manager.settings.remoteDNS), tint: .blue)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
    }

    // MARK: - 辅助视图

    private var remoteDNSPresets: [(String, String)] {
        [
            ("Cloudflare DoH (1.1.1.1)", "https://1.1.1.1/dns-query"),
            ("Google DoH (8.8.8.8)", "https://8.8.8.8/dns-query"),
            ("Quad9 DoH (9.9.9.9)", "https://9.9.9.9/dns-query")
        ]
    }

    private func dnsDisplayName(_ addr: String) -> String {
        if addr.contains("8.8.8.8") { return "Google DNS-over-HTTPS" }
        if addr.contains("9.9.9.9") { return "Quad9 DNS-over-HTTPS" }
        return "Cloudflare DNS-over-HTTPS"
    }

    private func dnsShortName(_ addr: String) -> String {
        if addr.contains("8.8.8.8") { return "8.8.8.8" }
        if addr.contains("9.9.9.9") { return "9.9.9.9" }
        return "1.1.1.1"
    }

    private func rowLabel(icon: String, color: Color, title: String, subtitle: String?) -> some View {
        HStack(spacing: 12) {
            GnoixSoftIconBadge(icon: icon, color: color, size: 30, iconSize: 14, cornerRadius: 8, isSoftTint: true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundColor(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func rowItem(icon: String, color: Color, title: String, subtitle: String?, trailingBadge: String?) -> some View {
        HStack(spacing: 10) {
            rowLabel(icon: icon, color: color, title: title, subtitle: subtitle)
            Spacer()
            if let trailingBadge {
                Text(trailingBadge)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color(UIColor.tertiarySystemFill))
                    .clipShape(Capsule())
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Color(UIColor.tertiaryLabel))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }

    private func toggleRow(icon: String, color: Color, title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            rowLabel(icon: icon, color: color, title: title, subtitle: subtitle)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(.accentColor)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
    }

    private var activeSuccessBanner: String? {
        guard let banner = clipboardToastMessage ?? manager.importBannerMessage, !banner.isEmpty else { return nil }
        return banner
    }

    private var activeErrorBanner: String? {
        guard let err = manager.lastError, !err.isEmpty else { return nil }
        return err
    }

    private func dismissBanner(_ text: String) {
        withAnimation(GnoixDS.select) {
            if clipboardToastMessage == text { clipboardToastMessage = nil }
            if manager.importBannerMessage == text { manager.dismissImportBanner() }
            if manager.lastError == text { manager.dismissLastError() }
        }
    }

    private func toastCard(text: String, icon: String, tint: Color, onClose: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(tint)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 12))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(GnoixDS.elevatedFill))
            }
            .buttonStyle(GnoixPressButtonStyle())
            .accessibilityLabel("关闭提示")
        }
        .padding(12)
        .gnoixCard(radius: GnoixDS.controlRadius, accentBorder: tint.opacity(0.28), tintWash: tint)
        .shadow(color: Color.black.opacity(0.12), radius: 12, x: 0, y: 4)
    }

    private func latencyColor(_ ms: Int, isURLDelay: Bool = false) -> Color {
        if isURLDelay {
            if ms < 600 { return .green }
            if ms < 1500 { return .orange }
            return .red
        }
        if ms < 150 { return .green }
        if ms < 350 { return .orange }
        return .red
    }

    private func pasteFromClipboardQuickly() {
        let clip = (UIPasteboard.general.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clip.isEmpty else {
            clipboardToastMessage = "剪贴板为空，请先复制 3x-ui 节点分享链接或订阅"
            return
        }
        if clip.hasPrefix("http://") || clip.hasPrefix("https://"), !clip.contains("\n") {
            Task {
                let res = await manager.addAndFetchSubscription(name: "", urlString: clip)
                clipboardToastMessage = res.message
            }
            return
        }
        let res = manager.importNodesFromText(clip)
        clipboardToastMessage = res.message
    }
}

// MARK: - 快捷导入弹窗（支持 3x-ui 分享链接 / Base64 / JSON / YAML / 订阅 URL）

struct ProxyQuickImportSheet: View {
    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject private var manager = ProxyVPNManager.shared

    @State private var rawInput: String = ""
    @State private var subName: String = ""
    @State private var isLoading = false
    @State private var resultMessage: String?
    @State private var isError = false

    private var looksLikeSingleSubscriptionURL: Bool {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("\n") else { return false }
        return trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 14) {
                    GnoixGroupedCard(
                        title: "粘贴节点或订阅",
                        footer: "支持 3x-ui 的 vless://（Reality/Vision/WS/gRPC）、vmess://、trojan://、ss://、hy2://、tuic://，以及 Clash YAML / sing-box JSON / http(s) 订阅。"
                    ) {
                        VStack(spacing: 10) {
                            HStack {
                                Text("粘贴文本或订阅地址")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(.secondary)
                                Spacer()
                                Button {
                                    if let str = UIPasteboard.general.string {
                                        rawInput = str
                                    }
                                } label: {
                                    Label("读取剪贴板", systemImage: "doc.on.clipboard")
                                        .font(.system(size: 12, weight: .semibold))
                                }
                            }

                            TextEditor(text: $rawInput)
                                .font(.system(size: 12, design: .monospaced))
                                .frame(minHeight: 150)
                                .padding(8)
                                .background(Color(UIColor.tertiarySystemGroupedBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                            if looksLikeSingleSubscriptionURL {
                                TextField("订阅名称（可选，如 机场主用）", text: $subName)
                                    .font(.system(size: 14.5))
                                    .padding(10)
                                    .background(Color(UIColor.tertiarySystemGroupedBackground))
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                        .padding(14)
                    }

                    if let resultMessage {
                        Text(resultMessage)
                            .font(.system(size: 12))
                            .foregroundColor(isError ? .red : .green)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                    }

                    Button {
                        performImport()
                    } label: {
                        HStack {
                            Spacer()
                            if isLoading {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                    .scaleEffect(0.85)
                                    .padding(.trailing, 4)
                            }
                            Text(looksLikeSingleSubscriptionURL ? "添加并拉取订阅" : "解析并导入节点")
                                .font(.system(size: 14.5, weight: .semibold))
                            Spacer()
                        }
                        .foregroundColor(.white)
                        .padding(.vertical, 13)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(rawInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color(UIColor.tertiaryLabel) : Color.accentColor)
                        )
                    }
                    .disabled(isLoading || rawInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(16)
            }
            .gnoixAmbientBackground()
            .navigationTitle("导入节点 / 订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
    }

    private func performImport() {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if looksLikeSingleSubscriptionURL {
            isLoading = true
            resultMessage = nil
            Task {
                let res = await manager.addAndFetchSubscription(name: subName, urlString: trimmed)
                isLoading = false
                isError = !res.success
                resultMessage = res.message
                if res.success {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        } else {
            let res = manager.importNodesFromText(trimmed)
            isError = (res.added == 0)
            resultMessage = res.message
            if res.added > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    presentationMode.wrappedValue.dismiss()
                }
            }
        }
    }
}
