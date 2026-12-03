import SwiftUI
import GnoixPluginKit

/// 下载管理中心 (悬浮弹窗变大展开面板)
public struct DownloadCenterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var downloadManager = IPAMarketDownloadManager.shared
    @State private var selectedNode: AccelerationNode = GitHubAccelerationHelper.currentNode
    @State private var showConfirmCancelAll: Bool = false
    
    public init() {}
    
    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // 1. 加速节点选择模块
                    accelerationNodeSection
                    
                    // 2. 批量控制快捷栏 (任务数 > 0 时显示)
                    if !downloadManager.activeTaskList.isEmpty {
                        batchControlBar
                    }
                    
                    // 3. 任务清单
                    if downloadManager.activeTaskList.isEmpty {
                        emptyTasksView
                    } else {
                        tasksListView
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("下载管理中心")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .gnoixConfirmationDialog(
                "确定要取消并清空所有下载任务吗？",
                isPresented: $showConfirmCancelAll,
                message: "已下载的未完成文件碎片将被清理。",
                headerIcon: "trash.slash.fill",
                headerTint: .red,
                cancelTitle: "保留任务"
            ) {
                [
                    GnoixConfirmationItem(
                        title: "全部取消",
                        icon: "trash.fill",
                        role: .destructive
                    ) {
                        let gen = UINotificationFeedbackGenerator()
                        gen.prepare()
                        gen.notificationOccurred(.warning)
                        downloadManager.cancelAll()
                    }
                ]
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onAppear {
            selectedNode = GitHubAccelerationHelper.currentNode
        }
        .onReceive(NotificationCenter.default.publisher(for: .gnoixAccelerationNodeChanged)) { _ in
            selectedNode = GitHubAccelerationHelper.currentNode
        }
    }
    
    // MARK: - 1. 加速节点切换模块
    private var accelerationNodeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "bolt.badge.automatic.fill")
                    .foregroundColor(.purple)
                    .font(.system(size: 14))
                Text("加速节点切换")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.primary)
                Spacer()
                Text("即时生效")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(GitHubAccelerationHelper.availableNodes) { node in
                        let isSelected = selectedNode.id == node.id
                        Button {
                            let gen = UIImpactFeedbackGenerator(style: .medium)
                            gen.prepare()
                            gen.impactOccurred()
                            selectedNode = node
                            downloadManager.switchAccelerationNode(to: node)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: node.icon)
                                    .font(.system(size: 12, weight: .semibold))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(node.name)
                                        .font(.system(size: 12, weight: .bold))
                                    Text(node.isDirect ? "官方直连" : "高速 CDN")
                                        .font(.system(size: 9))
                                        .opacity(0.85)
                                }
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 11, weight: .bold))
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                isSelected ?
                                AnyShapeStyle(LinearGradient(colors: [.purple, .indigo], startPoint: .leading, endPoint: .trailing)) :
                                AnyShapeStyle(Color(UIColor.secondarySystemGroupedBackground))
                            )
                            .foregroundColor(isSelected ? .white : .primary)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .shadow(color: isSelected ? Color.purple.opacity(0.3) : Color.black.opacity(0.04), radius: 3, x: 0, y: 1.5)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(12)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
    
    // MARK: - 2. 批量控制栏
    private var batchControlBar: some View {
        let taskList = downloadManager.activeTaskList
        let hasDownloading = taskList.contains { $0.isDownloading }
        
        return HStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.purple)
                    .frame(width: 8, height: 8)
                Text("\(taskList.count) 个活跃任务")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            
            Spacer()
            
            HStack(spacing: 8) {
                // 全部暂停 / 恢复
                Button {
                    let gen = UIImpactFeedbackGenerator(style: .light)
                    gen.prepare()
                    gen.impactOccurred()
                    if hasDownloading {
                        downloadManager.pauseAll()
                    } else {
                        downloadManager.resumeAll()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: hasDownloading ? "pause.fill" : "play.fill")
                            .font(.system(size: 11))
                        Text(hasDownloading ? "全部暂停" : "全部恢复")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.purple.opacity(0.12))
                    .foregroundColor(.purple)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                
                // 全部取消
                Button {
                    showConfirmCancelAll = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                        Text("全部取消")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(0.1))
                    .foregroundColor(.red)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 4)
    }
    
    // MARK: - 3. 任务清单
    private var tasksListView: some View {
        LazyVStack(spacing: 12) {
            ForEach(downloadManager.activeTaskList) { taskItem in
                taskCardRow(for: taskItem)
            }
        }
    }
    
    // 单个任务卡片
    private func taskCardRow(for item: DownloadTaskItem) -> some View {
        HStack(spacing: 12) {
            // 图标 (本地磁盘持久化缓存)
            MarketAppIconView(url: item.app.fullCoverURL, size: 50, cornerRadius: 12)
            
            // 信息与进度条
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.app.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    
                    Text(item.app.sourceName)
                        .font(.system(size: 9, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.purple.opacity(0.1))
                        .foregroundColor(.purple)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                
                // 进度条
                ProgressView(value: max(0.02, item.progress), total: 1.0)
                    .progressViewStyle(LinearProgressViewStyle(tint: item.isPaused ? .secondary : (item.isInstalling ? .green : .purple)))
                    .scaleEffect(x: 1, y: 0.8, anchor: .center)
                
                // 状态说明文本
                HStack {
                    if item.isInstalling {
                        Text(item.dest == .springboard ? "正在自签安装至桌面..." : "正在解压并安装至沙盒...")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.green)
                    } else if item.isPaused {
                        Text("已暂停 - \(item.downloadedText) / \(item.totalText)")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    } else {
                        let percent = Int(item.progress * 100)
                        Text("下载中: \(item.downloadedText) / \(item.totalText) (\(percent)%)")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
            }
            
            Spacer(minLength: 4)
            
            // 操作按钮区 (暂停/继续 + 取消)
            HStack(spacing: 8) {
                // 1. 暂停 / 恢复按钮
                if !item.isInstalling {
                    Button {
                        if item.isDownloading {
                            downloadManager.pauseDownload(appId: item.id)
                        } else if item.isPaused {
                            downloadManager.resumeDownload(app: item.app)
                        }
                    } label: {
                        ZStack {
                            Circle()
                                .fill(item.isPaused ? Color.blue.opacity(0.12) : Color.purple.opacity(0.12))
                                .frame(width: 34, height: 34)
                            Image(systemName: item.isPaused ? "play.fill" : "pause.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(item.isPaused ? .blue : .purple)
                        }
                    }
                    .buttonStyle(.plain)
                }
                
                // 2. 取消下载按钮
                Button {
                    let gen = UIImpactFeedbackGenerator(style: .medium)
                    gen.prepare()
                    gen.impactOccurred()
                    downloadManager.cancelDownload(appId: item.id)
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.red.opacity(0.12))
                            .frame(width: 34, height: 34)
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.red)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .shadow(color: .black.opacity(0.03), radius: 3, x: 0, y: 1)
    }
    
    // MARK: - 空状态视图
    private var emptyTasksView: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 46))
                .foregroundColor(.green.opacity(0.8))
                .padding(.top, 30)
            
            Text("当前无正在进行的下载任务")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.primary)
            
            Text("在商店中点击获取应用，将在此处统一管理多任务并发下载与自签安装。")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 30)
                .padding(.bottom, 30)
        }
        .frame(maxWidth: .infinity)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
