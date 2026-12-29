import SwiftUI
import GnoixPluginKit
import QuickLook

// MARK: - 原生 QuickLook 快速文件预览容器
struct QuickLookPreviewView: UIViewControllerRepresentable {
    let url: URL
    
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    
    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}
    
    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }
    
    class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            return url as QLPreviewItem
        }
    }
}

// MARK: - 主存储与文件管理视图
struct StorageManagementView: View {
    @StateObject private var storageManager = StorageManager.shared
    @Environment(\.dismiss) private var dismiss
    
    @State private var showingSafeCleanConfirm = false
    @State private var showingContainerCacheCleanConfirm = false
    @State private var showingCleanAllIPAsConfirm = false
    @State private var showingToast = false
    @State private var toastMessage = ""
    
    // 子管理页面导航状态
    @State private var activeCategory: StorageCategory?
    @State private var showingFileExplorer = false
    
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // 1. 顶部总览卡片（对齐系统设置：App 大小 + 文稿与数据）
                storageDashboardCard

                // 2. 紧凑双行快捷清理卡片
                quickCleanCard

                // 3. 按体积降序排列的分类明细
                categoriesSection

                // 3.5 App Group 共享容器（系统归入「系统数据」，独立展示）
                if storageManager.overview.sharedGroupBytes > 0 {
                    sharedGroupCard
                }

                // 4. 沙盒文件浏览器入口
                fileExplorerEntranceCard
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: 780)
            .frame(maxWidth: .infinity)
        }
        .gnoixAmbientBackground(tint: .purple)
        .gnoixSoftTopScrollEdge()
        .navigationTitle("存储与文件管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    storageManager.refreshStorage()
                } label: {
                    if storageManager.isScanning {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle())
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if showingToast {
                Text(toastMessage)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.85))
                    .clipShape(Capsule())
                    .shadow(radius: 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .padding(.bottom, 24)
            }
        }
        .sheet(item: $activeCategory) { cat in
            CategoryDetailSheetView(category: cat, storageManager: storageManager)
        }
        .sheet(isPresented: $showingFileExplorer) {
            NavigationStack {
                SandboxFolderBrowserView(
                    currentURL: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!,
                    title: "Documents (沙盒文档)"
                )
            }
        }
        .onAppear {
            storageManager.refreshStorageIfStale(maxAge: 15)
        }
    }
    
    // MARK: - 1. 顶部总览卡片（对齐 iOS 设置口径，极简布局）
    private var storageDashboardCard: some View {
        let topSummaries = Array(storageManager.overview.summaries.prefix(6))
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("已占用空间")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.secondary)

                    Text(storageManager.overview.formattedSettingsAligned)
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundColor(.primary)
                        .contentTransition(.numericText())
                }

                Spacer()

                Text("可用 \(storageManager.overview.formattedDeviceFree)")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color(UIColor.tertiarySystemFill), in: Capsule())
            }

            // App 大小 / 文稿与数据 双列拆分（直接对应系统设置）
            HStack(spacing: 10) {
                storageMetricPill(title: "App 大小", value: storageManager.overview.formattedAppBundle)
                storageMetricPill(title: "文稿与数据", value: storageManager.overview.formattedDocumentsAndData)
            }

            // 纤细多色占比条（严格按比例分配，避免溢出）
            GeometryReader { geo in
                let active = storageManager.overview.summaries
                let count = active.count
                let spacing: CGFloat = 2
                let usableWidth = max(0, geo.size.width - spacing * CGFloat(max(0, count - 1)))
                HStack(spacing: spacing) {
                    if active.isEmpty {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color(UIColor.tertiarySystemFill))
                            .frame(width: geo.size.width, height: 8)
                    } else {
                        ForEach(active) { sum in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(sum.category.color)
                                .frame(width: max(usableWidth * CGFloat(sum.percentage), 2), height: 8)
                        }
                    }
                }
            }
            .frame(height: 8)
            .clipShape(RoundedRectangle(cornerRadius: 4))

            if !topSummaries.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 8) {
                    ForEach(topSummaries) { sum in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(sum.category.color)
                                .frame(width: 7, height: 7)
                            Text(sum.category.title)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(sum.formattedSize)
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
        .padding(18)
        .gnoixCard(radius: GnoixDS.cardRadius, tintWash: .purple)
    }

    private func storageMetricPill(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Spacer(minLength: 6)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundColor(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(UIColor.tertiarySystemFill).opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 2. 合并快捷清理卡片（应用缓存 / 容器缓存）
    private var quickCleanCard: some View {
        VStack(spacing: 0) {
            quickCleanRow(
                icon: "sparkles",
                tint: .green,
                title: "应用缓存",
                subtitle: "临时文件、图片与日志",
                sizeBytes: storageManager.overview.safeCleanableBytes,
                action: { showingSafeCleanConfirm = true }
            )

            GnoixRowDivider(leadingInset: 58)

            quickCleanRow(
                icon: "cube.transparent.fill",
                tint: .blue,
                title: "容器缓存",
                subtitle: "多开应用 Caches 与 tmp",
                sizeBytes: storageManager.containerCacheBytes,
                action: { showingContainerCacheCleanConfirm = true }
            )
        }
        .gnoixCard(radius: GnoixDS.cardRadius)
        .alert("确定要清理临时缓存吗？", isPresented: $showingSafeCleanConfirm) {
            Button("取消", role: .cancel) { }
            Button("立即清理", role: .destructive) {
                Task {
                    let freed = await storageManager.cleanSafeCaches()
                    showToast(message: "已释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))")
                }
            }
        } message: {
            Text("将清空临时构建残留、网络与海报图片缓存及历史系统日志，不会删除书籍、账号与已安装应用。")
        }
        .alert("确定要清理所有容器缓存吗？", isPresented: $showingContainerCacheCleanConfirm) {
            Button("取消", role: .cancel) { }
            Button("立即清理", role: .destructive) {
                Task {
                    let freed = await storageManager.cleanContainerCaches()
                    showToast(message: "已释放容器缓存 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))")
                }
            }
        } message: {
            Text("将清空所有沙盒容器的 Library/Caches 与 tmp，保留文档、账号登录状态与配置。")
        }
    }

    private func quickCleanRow(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String,
        sizeBytes: Int64,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(tint.opacity(0.13))
                    .frame(width: 34, height: 34)
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(tint)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.primary)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if sizeBytes > 0 {
                Text(ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundColor(tint)
            }

            Button(action: action) {
                Text("清理")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(tint, in: Capsule())
            }
            .disabled(sizeBytes == 0)
            .opacity(sizeBytes == 0 ? 0.35 : 1.0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    // MARK: - 3. 分类深度管理列表（按体积降序，不含 App Group）
    private var sortedCategories: [StorageCategory] {
        StorageCategory.allCases
            .filter { $0 != .appGroup }
            .sorted { lhs, rhs in
                let lSize = categoryBytes(for: lhs)
                let rSize = categoryBytes(for: rhs)
                if lSize != rSize { return lSize > rSize }
                return lhs.title < rhs.title
            }
    }

    private var categoriesSection: some View {
        let cats = sortedCategories
        return VStack(alignment: .leading, spacing: 8) {
            Text("分类明细")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ForEach(cats) { cat in
                    let bytes = categoryBytes(for: cat)
                    Button {
                        activeCategory = cat
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(cat.color.opacity(bytes > 0 ? 0.13 : 0.07))
                                    .frame(width: 32, height: 32)
                                Image(systemName: cat.iconName)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(bytes > 0 ? cat.color : .secondary)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text(cat.title)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(bytes > 0 ? .primary : .secondary)

                                Text(categorySubtext(for: cat))
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer()

                            Text(categorySizeText(for: cat))
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                .foregroundColor(bytes > 0 ? .primary : .secondary)

                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                    }

                    if cat != cats.last {
                        GnoixRowDivider(leadingInset: 58)
                    }
                }
            }
            .gnoixCard(radius: GnoixDS.cardRadius)
        }
    }

    // MARK: - 3.5 App Group 共享容器独立卡片（系统归入「系统数据」）
    private var sharedGroupCard: some View {
        Button {
            activeCategory = .appGroup
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(StorageCategory.appGroup.color.opacity(0.13))
                        .frame(width: 34, height: 34)
                    Image(systemName: StorageCategory.appGroup.iconName)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(StorageCategory.appGroup.color)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("App Group 共享容器")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.primary)
                    Text("多开共享数据 · 系统归入「系统数据」")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Text(storageManager.overview.formattedSharedGroup)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundColor(.primary)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .gnoixCard(radius: GnoixDS.cardRadius)
        }
        .buttonStyle(GnoixPressButtonStyle())
    }

    // MARK: - 4. 完整沙盒文件浏览器入口
    private var fileExplorerEntranceCard: some View {
        Button {
            showingFileExplorer = true
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.blue.opacity(0.12))
                        .frame(width: 34, height: 34)
                    Image(systemName: "folder.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.blue)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("浏览沙盒文件")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.primary)
                    Text("查看 Documents 目录与导出管理")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .gnoixCard(radius: GnoixDS.cardRadius)
        }
        .buttonStyle(GnoixPressButtonStyle())
    }

    // MARK: - 辅助计算
    private func categoryBytes(for category: StorageCategory) -> Int64 {
        storageManager.overview.summaries.first(where: { $0.category == category })?.size ?? 0
    }

    private func categorySizeText(for category: StorageCategory) -> String {
        if let sum = storageManager.overview.summaries.first(where: { $0.category == category }) {
            return sum.formattedSize
        }
        return "0 KB"
    }

    private func categorySubtext(for category: StorageCategory) -> String {
        switch category {
        case .app:
            return "主程序、框架与内置资源"
        case .system:
            return "Library 数据与系统配置"
        case .appGroup:
            return "多开共享数据与扩展容器（只读）"
        case .ipas:
            return "\(storageManager.ipaItems.count) 个安装包文件"
        case .container:
            return "\(storageManager.containerItems.count) 个多开容器应用"
        case .books:
            return "\(storageManager.bookItems.count) 个本地书籍/漫画"
        case .media:
            return "图片、海报及音视频缓存"
        case .logs:
            return "\(storageManager.logItems.count) 个运行日志"
        case .temp:
            return "\(storageManager.tempItems.count) 个临时与解压残留"
        case .other:
            return "数据库与其它文档"
        }
    }
    
    private func showToast(message: String) {
        toastMessage = message
        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
            showingToast = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            withAnimation(.easeOut) {
                showingToast = false
            }
        }
    }
}

// MARK: - 分类深度管理详情弹窗 (CategoryDetailSheetView)
struct CategoryDetailSheetView: View {
    let category: StorageCategory
    @ObservedObject var storageManager: StorageManager
    @Environment(\.dismiss) private var dismiss
    
    @State private var showingCleanAllConfirm = false
    @State private var previewURL: URL?
    @State private var shareURL: URL?
    @State private var pendingDeleteItems: [StorageItem] = []
    @State private var showingDeleteConfirm = false
    
    var items: [StorageItem] {
        switch category {
        case .app: return storageManager.appItems
        case .ipas: return storageManager.ipaItems
        case .container: return storageManager.containerItems
        case .books: return storageManager.bookItems
        case .logs: return storageManager.logItems
        case .temp: return storageManager.tempItems
        case .other: return storageManager.otherItems
        case .media: return []
        case .system: return storageManager.systemItems
        case .appGroup: return storageManager.appGroupItems
        }
    }
    
    var body: some View {
        NavigationStack {
            Group {
                if category == .media {
                    mediaManagementView
                } else if items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "tray")
                            .font(.system(size: 44))
                            .foregroundColor(.secondary)
                        Text("暂无此类文件")
                            .font(.system(size: 15))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section {
                            ForEach(items) { item in
                                StorageItemRow(item: item, onShare: {
                                    shareURL = item.url
                                }, onPreview: {
                                    previewURL = item.url
                                })
                            }
                            .onDelete(perform: requestDelete)
                        } header: {
                            HStack {
                                Text("共 \(items.count) 项，总计 \(totalSizeFormatted)")
                                Spacer()
                                Text("左滑可单独删除")
                                    .font(.caption2)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle(category.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("完成") { dismiss() }
                }
                
                if category == .ipas && !items.isEmpty {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button(role: .destructive) {
                            showingCleanAllConfirm = true
                        } label: {
                            Text("全部清空")
                                .foregroundColor(.red)
                        }
                    }
                }
            }
            .alert("确定清空全部 \(category.title)？", isPresented: $showingCleanAllConfirm) {
                Button("取消", role: .cancel) { }
                Button("全部清空", role: .destructive) {
                    Task {
                        if category == .ipas {
                            await storageManager.cleanAllIPAs()
                        }
                    }
                }
            } message: {
                Text("将删除扫描到的全部 .ipa 安装包，以及位于 Documents / IPAs / Downloads / LiveContainer/IPAs / Export 目录下的 .deb、.dylib 文件。已安装的应用与容器不受影响。")
            }
            .confirmationDialog(
                deleteConfirmTitle,
                isPresented: $showingDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("删除", role: .destructive) { performPendingDelete() }
                Button("取消", role: .cancel) { pendingDeleteItems = [] }
            } message: {
                Text(deleteConfirmMessage)
            }
            .sheet(item: $previewURL) { url in
                QuickLookPreviewView(url: url)
            }
            .sheet(isPresented: Binding(
                get: { shareURL != nil },
                set: { if !$0 { shareURL = nil } }
            )) {
                if let url = shareURL {
                    ActivityView(activityItems: [url])
                }
            }
        }
    }
    
    private var totalSizeFormatted: String {
        let total = items.reduce(0) { $0 + $1.size }
        return ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }
    
    private func requestDelete(at offsets: IndexSet) {
        let targets = offsets.compactMap { items.indices.contains($0) ? items[$0] : nil }
        guard !targets.isEmpty else { return }
        pendingDeleteItems = targets
        showingDeleteConfirm = true
    }

    private func performPendingDelete() {
        let targets = pendingDeleteItems
        pendingDeleteItems = []
        _ = deleteStorageItems(targets, using: storageManager)
    }

    private var deleteConfirmTitle: String {
        if pendingDeleteItems.count > 1 {
            return "删除这 \(pendingDeleteItems.count) 项？"
        }
        return "删除「\(pendingDeleteItems.first?.name ?? "")」？"
    }

    private var deleteConfirmMessage: String {
        if category == .container {
            return "将连同该应用的数据容器一起删除（登录态、聊天记录、存档都会清空），且不可恢复。"
        }
        return "删除后不可恢复，请确认不再需要这些文件。"
    }
    
    // 专门针对媒体缓存的管理界面
    private var mediaManagementView: some View {
        List {
            Section("缓存说明") {
                Text("媒体缓存主要包含应用图标、网络图片以及已安装插件产生的临时缓存文件。清理后会自动按需重新下载，不影响任何个人数据。")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
            }
            
            Section {
                Button(role: .destructive) {
                    Task {
                        _ = await storageManager.cleanSafeCaches()
                        dismiss()
                    }
                } label: {
                    HStack {
                        Spacer()
                        Text("立即清理全部媒体缓存")
                            .font(.system(size: 15, weight: .semibold))
                        Spacer()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }
}

// MARK: - 单个文件条目行视图 (StorageItemRow)
struct StorageItemRow: View {
    let item: StorageItem
    var onShare: (() -> Void)? = nil
    var onPreview: (() -> Void)? = nil
    
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(item.iconColor.opacity(0.12))
                    .frame(width: 36, height: 36)
                Image(systemName: item.iconName)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(item.iconColor)
            }
            
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                
                HStack(spacing: 8) {
                    Text(item.formattedSize)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundColor(.primary)
                    
                    Text("•")
                        .foregroundColor(.secondary)
                    
                    Text(item.formattedDate)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
            
            Spacer()
            
            // 操作按钮群
            if !item.isDirectory {
                Button {
                    onPreview?()
                } label: {
                    Image(systemName: "eye")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.blue)
                        .padding(6)
                        .background(Color.blue.opacity(0.1))
                        .clipShape(Circle())
                }
                .buttonStyle(PlainButtonStyle())
                
                Button {
                    onShare?()
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.secondary)
                        .padding(6)
                        .background(Color(UIColor.tertiarySystemFill))
                        .clipShape(Circle())
                }
                .buttonStyle(PlainButtonStyle())
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 沙盒层级式文件夹浏览器 (SandboxFolderBrowserView)
struct SandboxFolderBrowserView: View {
    let currentURL: URL
    let title: String
    /// 根 Sheet 展示时提供「关闭」；递归推入子文件夹时使用系统返回按钮，避免右上角出现多余关闭按钮。
    let showsCloseButton: Bool
    
    @StateObject private var storageManager = StorageManager.shared
    @Environment(\.dismiss) private var dismiss
    
    @State private var items: [StorageItem] = []
    @State private var isLoading: Bool = true
    @State private var loadTask: Task<Void, Never>?
    @State private var previewURL: URL?
    @State private var shareURL: URL?
    @State private var showingDeleteProtectedAlert = false
    @State private var pendingDeleteItems: [StorageItem] = []
    @State private var showingDeleteConfirm = false
    @State private var blockedDeleteNames: [String] = []

    init(currentURL: URL, title: String, showsCloseButton: Bool = true) {
        self.currentURL = currentURL
        self.title = title
        self.showsCloseButton = showsCloseButton
    }
    
    var body: some View {
        List {
            if isLoading && items.isEmpty {
                HStack {
                    Spacer()
                    ProgressView("正在读取目录...")
                        .font(.system(size: 13.5))
                        .foregroundColor(.secondary)
                        .padding(.vertical, 40)
                    Spacer()
                }
                .listRowBackground(Color.clear)
            } else if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "folder")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("空文件夹")
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 40)
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(items) { item in
                        if item.isDirectory {
                            NavigationLink {
                                SandboxFolderBrowserView(currentURL: item.url, title: item.name, showsCloseButton: false)
                            } label: {
                                StorageItemRow(item: item)
                            }
                        } else {
                            StorageItemRow(item: item, onShare: {
                                shareURL = item.url
                            }, onPreview: {
                                previewURL = item.url
                            })
                        }
                    }
                    .onDelete(perform: requestDelete)
                } header: {
                    Text("\(items.count) 个项目")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .onAppear {
            loadItems()
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
        }
        .sheet(item: $previewURL) { url in
            QuickLookPreviewView(url: url)
        }
        .sheet(isPresented: Binding(
            get: { shareURL != nil },
            set: { if !$0 { shareURL = nil } }
        )) {
            if let url = shareURL {
                ActivityView(activityItems: [url])
            }
        }
        .confirmationDialog(
            pendingDeleteItems.count > 1 ? "删除这 \(pendingDeleteItems.count) 项？" : "删除「\(pendingDeleteItems.first?.name ?? "")」？",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) { performPendingDelete() }
            Button("取消", role: .cancel) { pendingDeleteItems = [] }
        } message: {
            Text("删除后不可恢复；核心数据库、证书与容器/书库等关键目录会自动跳过。")
        }
        .alert("核心系统文件受保护", isPresented: $showingDeleteProtectedAlert) {
            Button("我知道了") { }
        } message: {
            Text(blockedDeleteNames.isEmpty
                 ? "该文件包含核心数据库、签名证书或关键目录，禁止直接删除以防止应用功能异常。"
                 : "已跳过受保护项：\(blockedDeleteNames.joined(separator: "、"))。\n它们包含核心数据库、签名证书或容器/书库等关键目录。")
        }
    }
    
    private func loadItems() {
        loadTask?.cancel()
        isLoading = true
        let targetURL = currentURL
        loadTask = Task {
            let loaded = await storageManager.listContentsAsync(of: targetURL)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                items = loaded
                isLoading = false
            }
        }
    }
    
    private func requestDelete(at offsets: IndexSet) {
        let targets = offsets.compactMap { items.indices.contains($0) ? items[$0] : nil }
        guard !targets.isEmpty else { return }
        pendingDeleteItems = targets
        showingDeleteConfirm = true
    }

    private func performPendingDelete() {
        let targets = pendingDeleteItems
        pendingDeleteItems = []
        let blocked = deleteStorageItems(targets, using: storageManager)
        loadItems()
        if !blocked.isEmpty {
            blockedDeleteNames = blocked
            showingDeleteProtectedAlert = true
        }
    }
}

// 系统分享包装
struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]
    let applicationActivities: [UIActivity]? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: applicationActivities)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - 存储项删除统一入口
/// 删除存储项：受保护项跳过并返回其名称；容器应用（.app）一律交给容器管理器整包清理，
/// 避免只删 .app 留下孤儿数据容器。
@MainActor
@discardableResult
fileprivate func deleteStorageItems(_ targets: [StorageItem], using storage: StorageManager) -> [String] {
    var blocked: [String] = []
    var didRescanContainers = false

    for item in targets {
        if item.isSystemProtected {
            blocked.append(item.name)
            continue
        }
        if item.url.pathExtension.lowercased() == "app" {
            var app = GnoixContainerManager.shared.installedApps.first {
                $0.appURL.standardizedFileURL == item.url.standardizedFileURL
            }
            if app == nil, !didRescanContainers {
                GnoixContainerService.shared.scanInstalledApps(force: true)
                didRescanContainers = true
                app = GnoixContainerManager.shared.installedApps.first {
                    $0.appURL.standardizedFileURL == item.url.standardizedFileURL
                }
            }
            if let app {
                GnoixContainerService.shared.deleteApp(app)
                continue
            }
        }
        _ = storage.deleteItem(item)
    }
    storage.refreshStorage()
    return blocked
}
