import SwiftUI

/// 代理节点列表：搜索、协议标签、TCP 测速与一键切换。
public struct ProxyNodeListView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = ProxyVPNManager.shared

    @State private var searchText: String = ""
    @State private var showingImportSheet = false
    @State private var editorRoute: NodeEditorRoute?
    @State private var collapsedGroupIDs: Set<String> = []

    private enum NodeEditorRoute: Identifiable {
        case add
        case edit(ProxyNode)

        var id: String {
            switch self {
            case .add: return "add"
            case .edit(let node): return "edit-\(node.id)"
            }
        }

        var node: ProxyNode? {
            switch self {
            case .add: return nil
            case .edit(let node): return node
            }
        }
    }

    public init() {}

    private var filteredNodes: [ProxyNode] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return manager.nodes }
        let subNames = Dictionary(uniqueKeysWithValues: manager.subscriptions.map { ($0.id, $0.name.lowercased()) })
        return manager.nodes.filter { node in
            node.name.lowercased().contains(q)
            || node.protocolSummaryTag.lowercased().contains(q)
            || node.server.lowercased().contains(q)
            || (node.subscriptionID.flatMap { subNames[$0] }?.contains(q) ?? false)
        }
    }

    /// 按订阅名称分组：订阅按添加顺序，手动添加（无订阅归属或订阅已不存在）归最后一组。
    /// 组内保持节点原序（订阅更新时新节点追加在后，分组后视觉顺序稳定）。
    private struct NodeGroup: Identifiable {
        let id: String
        let title: String
        let nodes: [ProxyNode]
    }

    private var groupedNodes: [NodeGroup] {
        let filtered = filteredNodes
        var groups: [NodeGroup] = []
        for sub in manager.subscriptions {
            let nodes = filtered.filter { $0.subscriptionID == sub.id }
            if !nodes.isEmpty {
                groups.append(NodeGroup(id: "sub-\(sub.id)", title: sub.name, nodes: nodes))
            }
        }
        let knownIDs = Set(manager.subscriptions.map(\.id))
        let manual = filtered.filter { node in
            guard let sid = node.subscriptionID else { return true }
            return !knownIDs.contains(sid)
        }
        if !manual.isEmpty {
            groups.append(NodeGroup(id: "manual", title: "手动添加", nodes: manual))
        }
        return groups
    }

    public var body: some View {
        VStack(spacing: 0) {
            ProxyTopBar(
                leadingSystemName: "chevron.left",
                leadingAccessibilityLabel: "返回，节点列表",
                leadingAction: { dismiss() }
            ) {
                Menu {
                    Button {
                        editorRoute = .add
                    } label: {
                        Label("手动添加节点", systemImage: "plus.circle")
                    }
                    Button {
                        showingImportSheet = true
                    } label: {
                        Label("粘贴链接 / 导入订阅", systemImage: "doc.on.clipboard")
                    }
                } label: {
                    ProxyCircleIconLabel(systemName: "plus", iconSize: 15)
                }
                .accessibilityLabel("添加或导入节点")
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.secondary)
                TextField("搜索节点名称、协议或域名", text: $searchText)
                    .font(.system(size: 14))
                    .autocorrectionDisabled()
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GnoixDS.cardSurface))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(GnoixDS.cardBorder, lineWidth: 0.6))
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
            .frame(maxWidth: 720)

            ScrollView {
            VStack(spacing: 12) {
                actionToolbarCard
                latencyCaption

                if filteredNodes.isEmpty {
                    emptyStateCard
                } else {
                    ForEach(groupedNodes) { group in
                        nodeGroupSection(group)
                    }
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
        .sheet(isPresented: $showingImportSheet) {
            ProxyQuickImportSheet()
        }
        .sheet(item: $editorRoute) { route in
            ProxyNodeEditorView(node: route.node)
        }
    }

    /// 订阅分组：组头（订阅名 + 节点数，可折叠）+ 组内节点卡。搜索时强制展开命中组。
    @ViewBuilder
    private func nodeGroupSection(_ group: NodeGroup) -> some View {
        let searching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let collapsed = !searching && collapsedGroupIDs.contains(group.id)
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if collapsedGroupIDs.contains(group.id) {
                        collapsedGroupIDs.remove(group.id)
                    } else {
                        collapsedGroupIDs.insert(group.id)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.secondary)
                    Text(group.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text("\(group.nodes.count)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color(UIColor.tertiarySystemFill))
                        .clipShape(Capsule())
                    Spacer()
                }
                .contentShape(Rectangle())
                .padding(.horizontal, 4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(group.title)，\(group.nodes.count) 个节点，\(collapsed ? "已折叠" : "已展开")")

            if !collapsed {
                VStack(spacing: 0) {
                    ForEach(Array(group.nodes.enumerated()), id: \.element.id) { index, node in
                        if index > 0 {
                            GnoixRowDivider(leadingInset: 52)
                        }
                        nodeRow(node)
                    }
                }
                .gnoixCard(radius: GnoixDS.cardRadius)
            }
        }
    }

    private var actionToolbarCard: some View {
        HStack(spacing: 10) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if manager.isTestingLatency {
                    manager.cancelLatencyTest()
                } else {
                    Task { await manager.testAllNodesLatency(autoSelectFastest: false) }
                }
            } label: {
                HStack(spacing: 6) {
                    if manager.isTestingLatency {
                        ProgressView().scaleEffect(0.8)
                    } else {
                        Image(systemName: "speedometer")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    Text(manager.isTestingLatency ? "取消测速" : "全部测速")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Color(UIColor.tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(GnoixPressButtonStyle())
            .disabled(manager.nodes.isEmpty)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task { await manager.testAllNodesLatency(autoSelectFastest: true) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("自动选优")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundColor(.accentColor)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(GnoixPressButtonStyle())
            .disabled(manager.isTestingLatency || manager.nodes.isEmpty)
        }
        .padding(10)
        .gnoixCard(radius: GnoixDS.cardRadius)
    }

    private var latencyCaption: some View {
        Text("左 TCP 握手 · 右 经节点 HTTPS 全程（含握手，约为左值数倍属正常）")
            .font(.system(size: 10.5))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
    }

    private func nodeRow(_ node: ProxyNode) -> some View {
        let isSelected = (manager.selectedNode?.id == node.id)

        return HStack(spacing: 12) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                manager.selectNode(node)
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(isSelected ? Color.accentColor : Color(UIColor.tertiarySystemFill))
                            .frame(width: 28, height: 28)
                        Image(systemName: isSelected ? "checkmark" : "antenna.radiowaves.left.and.right")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(isSelected ? .white : .secondary)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(node.name)
                            .font(.system(size: 14.5, weight: isSelected ? .bold : .medium))
                            .foregroundColor(.primary)
                            .lineLimit(1)

                        HStack(spacing: 6) {
                            Text(node.protocolSummaryTag)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(.blue)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.blue.opacity(0.12))
                                .clipShape(Capsule())

                            Text(node.redactedEndpointSummary)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    if manager.testingNodeIDs.contains(node.id)
                        && node.lastLatencyMs == nil
                        && node.lastLatencyFailed == nil
                        && node.lastURLTestLatencyMs == nil
                        && node.lastURLTestFailed == nil {
                        ProgressView()
                            .scaleEffect(0.75)
                            .padding(.horizontal, 6)
                    } else {
                        latencyPill(node)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    Task { await manager.testSingleNodeLatency(node) }
                } label: {
                    Label("测试延迟", systemImage: "speedometer")
                }
                .disabled(manager.testingNodeIDs.contains(node.id))

                Button {
                    editorRoute = .edit(node)
                } label: {
                    Label("编辑节点", systemImage: "pencil")
                }
                Button {
                    manager.duplicateNode(node)
                } label: {
                    Label("复制节点", systemImage: "plus.square.on.square")
                }
                Divider()
                Button(role: .destructive) {
                    manager.deleteNode(node)
                } label: {
                    Label("删除节点", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.secondary)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("节点操作 \(node.name)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .contextMenu {
            Button {
                Task { await manager.testSingleNodeLatency(node) }
            } label: {
                Label("测试延迟", systemImage: "speedometer")
            }
            .disabled(manager.testingNodeIDs.contains(node.id))

            Button {
                editorRoute = .edit(node)
            } label: {
                Label("编辑节点", systemImage: "pencil")
            }
            Button {
                manager.duplicateNode(node)
            } label: {
                Label("复制节点", systemImage: "plus.square.on.square")
            }
            Divider()
            Button(role: .destructive) {
                manager.deleteNode(node)
            } label: {
                Label("删除节点", systemImage: "trash")
            }
        }
    }

    /// 延迟徽章：
    /// - 仅单侧有值（VPN 未连接或仅测单侧）直接显示 `120 ms` / `超时` / `UDP`，不出现多余占位符；
    /// - VPN 已连接并完成双延迟探测时显示 `TCP / 经节点 ms`（或对应超时组合），色阶以右值为准。
    @ViewBuilder
    private func latencyPill(_ node: ProxyNode) -> some View {
        let isUDP = (node.protocolType == .hysteria2 || node.protocolType == .tuic)
        let leftMs = node.lastLatencyMs
        let leftFailed = (node.lastLatencyFailed == true)
        let rightMs = node.lastURLTestLatencyMs
        let rightFailed = (node.lastURLTestFailed == true)

        if let pill = buildLatencyPillDisplay(
            isUDP: isUDP,
            leftMs: leftMs,
            leftFailed: leftFailed,
            leftTestedUDP: (isUDP && node.lastLatencyFailed == false && leftMs == nil),
            rightMs: rightMs,
            rightFailed: rightFailed
        ) {
            Text(pill.text)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundColor(pill.color)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(pill.color.opacity(0.12))
                .clipShape(Capsule())
                .accessibilityLabel(pill.accessibility)
        }
    }

    private func buildLatencyPillDisplay(
        isUDP: Bool,
        leftMs: Int?,
        leftFailed: Bool,
        leftTestedUDP: Bool,
        rightMs: Int?,
        rightFailed: Bool
    ) -> (text: String, color: Color, accessibility: String)? {
        let leftToken: String? = {
            if isUDP && (leftTestedUDP || rightMs != nil || rightFailed) { return "UDP" }
            if let l = leftMs { return "\(l)" }
            if leftFailed { return "超时" }
            return nil
        }()

        if let r = rightMs {
            let color: Color = r < 600 ? .green : (r < 1500 ? .orange : .red)
            if let l = leftToken {
                return ("\(l) / \(r) ms", color, "TCP 延迟 \(l)，经节点延迟 \(r) 毫秒")
            }
            return ("\(r) ms", color, "经节点延迟 \(r) 毫秒")
        }

        if rightFailed {
            if let l = leftToken, l != "超时" {
                let leftDisplay = (l == "UDP") ? "UDP" : "\(l)ms"
                return ("\(leftDisplay) / 超时", .red, "TCP 延迟 \(l)，经节点测试超时")
            }
            return ("超时", .red, "节点测试超时")
        }

        if leftFailed {
            return ("超时", .red, "TCP 建连超时")
        }
        if let l = leftMs {
            let color: Color = l < 150 ? .green : (l < 350 ? .orange : .red)
            return ("\(l) ms", color, "TCP 延迟 \(l) 毫秒")
        }
        if leftTestedUDP {
            return ("UDP", .secondary, "UDP 协议节点，连接 VPN 后可测全程延迟")
        }
        return nil
    }

    private var emptyStateCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "server.rack")
                .font(.system(size: 30))
                .foregroundColor(.secondary)
            Text(manager.nodes.isEmpty ? "暂无代理节点" : "未找到匹配的节点")
                .font(.system(size: 15, weight: .semibold))
            Text(manager.nodes.isEmpty ? "可点击右上角 + 粘贴节点链接或导入订阅。" : "请更换搜索关键词。")
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            if manager.nodes.isEmpty {
                HStack(spacing: 10) {
                    Button("手动添加节点") {
                        editorRoute = .add
                    }
                    .font(.system(size: 13.5, weight: .semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.14))
                    .foregroundColor(.accentColor)
                    .clipShape(Capsule())

                    Button("导入节点") {
                        showingImportSheet = true
                    }
                    .font(.system(size: 13.5, weight: .semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color(UIColor.tertiarySystemFill))
                    .foregroundColor(.primary)
                    .clipShape(Capsule())
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .gnoixCard(radius: GnoixDS.cardRadius)
    }
}
