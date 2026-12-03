import SwiftUI
import GnoixPluginKit

/// GitHub 加速服务设置视图 (支持自定义线路、测速、故障转移与全局同步)
public struct GitHubAccelerationSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    
    @State private var nodes: [AccelerationNode] = GitHubAccelerationHelper.availableNodes
    @State private var currentNode: AccelerationNode = GitHubAccelerationHelper.currentNode
    
    // 测速状态：node.id -> 延迟毫秒数 (-1 表示超时/失败)
    @State private var latencies: [String: Int] = [:]
    @State private var isTestingAll: Bool = false
    @State private var isSyncingHiWiki: Bool = false
    
    // 添加/编辑自定义节点弹窗
    @State private var showingAddSheet: Bool = false
    @State private var editingNode: AccelerationNode? = nil
    @State private var inputName: String = ""
    @State private var inputPrefix: String = ""
    @State private var inputDesc: String = ""
    
    // 恢复默认提示框
    @State private var showingResetAlert: Bool = false
    
    // 提示 Toast
    @State private var toastMessage: String = ""
    @State private var showToast: Bool = false
    
    public init() {}
    
    public var body: some View {
        List {
            // 当前生效线路摘要
            activeSummarySection
            
            // HiWiki 镜像云端同步模块
            hiwikiSyncSection
            
            // 线路列表
            nodesSection
            
            // 底部高级重置与说明
            footerSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("GitHub 加速设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                HStack(spacing: 12) {
                    // HiWiki 云端镜像同步
                    Button {
                        syncFromHiWiki()
                    } label: {
                        if isSyncingHiWiki {
                            ProgressView()
                                .scaleEffect(0.8)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(isSyncingHiWiki)
                    
                    // 一键测速
                    Button {
                        runLatencyTestAll()
                    } label: {
                        if isTestingAll {
                            ProgressView()
                                .scaleEffect(0.8)
                        } else {
                            Image(systemName: "gauge.with.needle")
                        }
                    }
                    .disabled(isTestingAll)
                    
                    // 新增自定义节点
                    Button {
                        openAddSheet()
                    } label: {
                        Image(systemName: "plus")
                            .fontWeight(.semibold)
                    }
                }
            }
        }
        .sheet(isPresented: $showingAddSheet) {
            nodeEditSheet
        }
        .alert("恢复默认加速节点", isPresented: $showingResetAlert) {
            Button("取消", role: .cancel) {}
            Button("恢复默认", role: .destructive) {
                GitHubAccelerationHelper.resetToDefaults()
                reloadNodes()
                triggerToast("已恢复默认加速节点列表")
            }
        } message: {
            Text("将清空自定义节点并重置为官方预设的优质节点列表。")
        }
        .overlay(alignment: .top) {
            if showToast {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text(toastMessage)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.black.opacity(0.85))
                .clipShape(Capsule())
                .shadow(color: .black.opacity(0.15), radius: 8, x: 0, y: 4)
                .transition(.move(edge: .top).combined(with: .opacity))
                .padding(.top, 12)
                .zIndex(100)
            }
        }
        .onAppear {
            reloadNodes()
        }
        .onReceive(NotificationCenter.default.publisher(for: .gnoixAccelerationNodesUpdated)) { _ in
            reloadNodes()
        }
        .onReceive(NotificationCenter.default.publisher(for: .gnoixAccelerationNodeChanged)) { _ in
            currentNode = GitHubAccelerationHelper.currentNode
        }
    }
    
    // MARK: - 1. 当前生效线路摘要
    private var activeSummarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(LinearGradient(colors: [.purple, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 38, height: 38)
                        Image(systemName: currentNode.icon)
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.white)
                    }
                    
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(currentNode.name)
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(.primary)
                            if currentNode.isDirect {
                                Text("直连")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundColor(.blue)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.blue.opacity(0.12))
                                    .clipShape(Capsule())
                            } else if currentNode.isCustom {
                                Text("自定义")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundColor(.orange)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.12))
                                    .clipShape(Capsule())
                            }
                        }
                        
                        Text(currentNode.prefix.isEmpty ? "GitHub 官方直连通道" : currentNode.prefix)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    
                    Spacer()
                    
                    // 延迟标签
                    if let ms = latencies[currentNode.id] {
                        latencyBadge(ms: ms)
                    }
                }
                
                Divider()
                
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11))
                        .foregroundColor(.green)
                    Text("已全局同步：软件更新 · 商店应用源 · IPA下载")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("当前生效主线路")
        } footer: {
            Text("在此处选择或添加的加速线路，将立即同步生效于版本更新检查、测试版构建获取、应用源数据同步与应用商店下载中。")
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
        }
    }
    
    // MARK: - 2. HiWiki 镜像云端同步模块
    private var hiwikiSyncSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(LinearGradient(colors: [.orange, .pink], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 36, height: 36)
                        Image(systemName: "globe.badge.chevron.backward")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                    }
                    
                    VStack(alignment: .leading, spacing: 2) {
                        Text("HiWiki 镜像测速源")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.primary)
                        
                        Text("实时动态抓取当前全球状态为 OK 的高带宽加速镜像")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                    
                    Spacer()
                }
                
                HStack(spacing: 8) {
                    Button {
                        syncFromHiWiki()
                    } label: {
                        HStack(spacing: 6) {
                            if isSyncingHiWiki {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                    .scaleEffect(0.75)
                                Text("正在从 HiWiki 同步...")
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                Text("一键同步健康服务器")
                            }
                        }
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(LinearGradient(colors: [.purple, .indigo], startPoint: .leading, endPoint: .trailing))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .disabled(isSyncingHiWiki)
                    
                    Link(destination: URL(string: "https://git.hiwiki.org/zh-CN/mirrors")!) {
                        Image(systemName: "safari")
                            .font(.system(size: 15))
                            .foregroundColor(.purple)
                            .frame(width: 38, height: 34)
                            .background(Color.purple.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                
                if let lastDate = GitHubAccelerationHelper.lastSyncDate {
                    HStack {
                        Text("上次同步时间: \(formattedDate(lastDate))")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("云端同步")
        } footer: {
            Text("同步源: https://git.hiwiki.org/zh-CN/mirrors。点击后系统将通过接口自动拉取监控平台中延迟最低且状态正常 (status: ok) 的所有镜像服务器，并平滑融合至下方列表中。")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }
    
    // MARK: - 3. 线路列表
    private var nodesSection: some View {
        Section {
            ForEach(nodes) { node in
                let isSelected = node.id == currentNode.id
                Button {
                    selectNode(node)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: node.icon)
                            .font(.system(size: 16))
                            .foregroundColor(isSelected ? .purple : .secondary)
                            .frame(width: 24)
                        
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(node.name)
                                    .font(.system(size: 15, weight: isSelected ? .semibold : .medium))
                                    .foregroundColor(.primary)
                                
                                if node.isCustom {
                                    Text("自定义")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundColor(.orange)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(Color.orange.opacity(0.12))
                                        .clipShape(Capsule())
                                }
                            }
                            
                            if !node.desc.isEmpty {
                                Text(node.desc)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            
                            if !node.prefix.isEmpty {
                                Text(node.prefix)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundColor(Color(UIColor.tertiaryLabel))
                                    .lineLimit(1)
                            }
                        }
                        
                        Spacer()
                        
                        // 测速徽章
                        if let ms = latencies[node.id] {
                            latencyBadge(ms: ms)
                        }
                        
                        // 选中对勾
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(.purple)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if node.isCustom {
                        Button(role: .destructive) {
                            deleteCustomNode(node)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        
                        Button {
                            openEditSheet(node)
                        } label: {
                            Label("编辑", systemImage: "pencil")
                        }
                        .tint(.blue)
                    }
                }
            }
        } header: {
            HStack {
                Text("所有可用线路 (\(nodes.count))")
                Spacer()
                if isTestingAll {
                    Text("测速中...")
                        .font(.system(size: 11))
                        .foregroundColor(.purple)
                }
            }
        } footer: {
            Text("左滑自定义节点可编辑或删除。遇到线路不稳定时，可随时点击右上角仪表盘测速挑选最低延迟节点，或点击【+】添加自己搭建的加速前缀。")
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
        }
    }
    
    // MARK: - 3. 底部重置操作
    private var footerSection: some View {
        Section {
            Button(role: .destructive) {
                showingResetAlert = true
            } label: {
                HStack {
                    Spacer()
                    Image(systemName: "arrow.counterclockwise")
                    Text("恢复默认加速节点")
                    Spacer()
                }
                .font(.system(size: 14, weight: .medium))
            }
        }
    }
    
    // MARK: - 延迟小标签
    @ViewBuilder
    private func latencyBadge(ms: Int) -> some View {
        if ms < 0 {
            Text("超时")
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundColor(.red)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.red.opacity(0.12))
                .clipShape(Capsule())
        } else {
            let color: Color = ms < 400 ? .green : (ms < 1000 ? .orange : .red)
            Text("\(ms)ms")
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundColor(color)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(color.opacity(0.12))
                .clipShape(Capsule())
        }
    }
    
    // MARK: - 编辑/添加弹窗 Sheet
    private var nodeEditSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("线路名称 (如: 我的自建代理 / CF Worker)", text: $inputName)
                        .autocorrectionDisabled()
                    
                    TextField("代理前缀 URL (如: https://ghproxy.net/)", text: $inputPrefix)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    
                    TextField("说明或备注 (选填)", text: $inputDesc)
                } header: {
                    Text("线路基本配置")
                } footer: {
                    Text("代理前缀通常以 https:// 开头并以 / 结尾，例如 https://gh-proxy.com/ 或自己反代的域名。请求时将自动拼接在 GitHub 链接前。")
                }
                
                Section {
                    Button {
                        if let clip = UIPasteboard.general.string, !clip.isEmpty {
                            inputPrefix = clip
                        }
                    } label: {
                        HStack {
                            Image(systemName: "doc.on.clipboard")
                            Text("从剪贴板粘贴前缀")
                        }
                    }
                }
            }
            .navigationTitle(editingNode == nil ? "添加加速节点" : "编辑加速节点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        showingAddSheet = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        saveNode()
                    }
                    .fontWeight(.bold)
                    .disabled(inputName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || inputPrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
    
    // MARK: - 操作逻辑
    
    private func reloadNodes() {
        nodes = GitHubAccelerationHelper.availableNodes
        currentNode = GitHubAccelerationHelper.currentNode
    }
    
    private func selectNode(_ node: AccelerationNode) {
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.prepare()
        gen.impactOccurred()
        
        GitHubAccelerationHelper.currentNode = node
        currentNode = node
        triggerToast("已切换为主线路: \(node.name)")
    }
    
    private func openAddSheet() {
        editingNode = nil
        inputName = ""
        inputPrefix = ""
        inputDesc = ""
        showingAddSheet = true
    }
    
    private func openEditSheet(_ node: AccelerationNode) {
        editingNode = node
        inputName = node.name
        inputPrefix = node.prefix
        inputDesc = node.desc
        showingAddSheet = true
    }
    
    private func saveNode() {
        if let editing = editingNode {
            GitHubAccelerationHelper.updateNode(
                id: editing.id,
                name: inputName,
                prefix: inputPrefix,
                desc: inputDesc
            )
            triggerToast("已更新自定义线路《\(inputName)》")
        } else {
            let newNode = GitHubAccelerationHelper.addCustomNode(
                name: inputName,
                prefix: inputPrefix,
                desc: inputDesc
            )
            // 自动选中新添加的自定义节点
            GitHubAccelerationHelper.currentNode = newNode
            triggerToast("已添加并启用新线路《\(inputName)》")
        }
        showingAddSheet = false
        reloadNodes()
    }
    
    private func deleteCustomNode(_ node: AccelerationNode) {
        GitHubAccelerationHelper.deleteNode(id: node.id)
        reloadNodes()
        triggerToast("已删除自定义节点《\(node.name)》")
    }
    
    private func runLatencyTestAll() {
        isTestingAll = true
        latencies.removeAll()
        
        Task {
            await withTaskGroup(of: (String, Int?).self) { group in
                for node in nodes {
                    group.addTask {
                        let ms = await GitHubAccelerationHelper.testLatency(for: node)
                        return (node.id, ms)
                    }
                }
                
                for await (id, ms) in group {
                    await MainActor.run {
                        self.latencies[id] = ms ?? -1
                    }
                }
            }
            
            await MainActor.run {
                self.isTestingAll = false
                triggerToast("所有节点测速完成")
            }
        }
    }
    
    private func triggerToast(_ msg: String) {
        toastMessage = msg
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            showToast = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            withAnimation(.easeInOut(duration: 0.25)) {
                showToast = false
            }
        }
    }
    
    private func syncFromHiWiki() {
        guard !isSyncingHiWiki else { return }
        isSyncingHiWiki = true
        
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.prepare()
        gen.impactOccurred()
        
        Task {
            do {
                let (count, topKey) = try await GitHubAccelerationHelper.syncMirrorsFromHiWiki()
                await MainActor.run {
                    self.isSyncingHiWiki = false
                    self.reloadNodes()
                    let notifGen = UINotificationFeedbackGenerator()
                    notifGen.prepare()
                    notifGen.notificationOccurred(.success)
                    if let key = topKey {
                        self.triggerToast("成功同步 \(count) 个健康服务器！推荐首选: \(key)")
                    } else {
                        self.triggerToast("成功从 HiWiki 同步 \(count) 个可用镜像！")
                    }
                }
            } catch {
                await MainActor.run {
                    self.isSyncingHiWiki = false
                    let notifGen = UINotificationFeedbackGenerator()
                    notifGen.prepare()
                    notifGen.notificationOccurred(.error)
                    self.triggerToast("同步失败: \(error.localizedDescription)")
                }
            }
        }
    }
    
    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
