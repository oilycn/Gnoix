//
//  SystemLogView.swift
//  Gnoix
//
//  Compact system log viewer with search, filtering, export and diagnostics.
//

import SwiftUI
import GnoixPluginKit

public struct SystemLogView: View {
    @ObservedObject private var logManager = SystemLogManager.shared

    @State private var searchText = ""
    @State private var selectedFilter: LogFilter
    @State private var showingClearConfirm = false
    @State private var showingBugReportSheet = false
    @State private var showingCrashDetail = false
    @State private var selectedLogDetail: SystemLogEntry?
    @State private var copyNotice: String?

    // 跟随与新增提示
    @State private var isFollowingLatest = true
    @State private var pendingNewCount = 0
    @State private var lastObservedCount = 0
    /// 滚动度量容器：用引用类型承载，避免每帧滚动都触发 SwiftUI 重绘
    @State private var scrollMetrics = LogScrollMetrics()

    // 派生结果缓存：避免每次 body 求值都全量扫描万级日志
    @State private var snapshot: LogSnapshot
    @State private var rebuildWorkItem: DispatchWorkItem?

    public enum LogFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case cert = "自签"
        case container = "沙盒"
        case errors = "警告与错误"

        public var id: String { rawValue }
    }

    /// - Parameter initialFilter: 初始筛选条件（默认展示全部，便于预览与深链场景）
    public init(initialFilter: LogFilter = .all) {
        _selectedFilter = State(initialValue: initialFilter)
        _snapshot = State(initialValue: Self.buildSnapshot(
            logs: SystemLogManager.shared.logs,
            filter: initialFilter,
            query: ""
        ))
        _lastObservedCount = State(initialValue: SystemLogManager.shared.logs.count)
    }

    // MARK: - 派生数据（单次遍历同时产出可见列表与分类计数）

    struct LogSnapshot {
        var visible: [SystemLogEntry] = []
        var total = 0
        var cert = 0
        var container = 0
        var errors = 0
    }

    private static let certTagHints = [
        "AutoSignManager", "SigningEngine", "AppleAuthService", "CertDiagnosis", "OTAInstaller", "LocalNet"
    ]
    private static let certMessageHints = ["证书", "签名", "OTA", "UDID"]
    private static let containerTagHints = [
        "GnoixContainer", "LCMachOHelper", "SideRust", "SideFFI", "SideSigner", "JITLess"
    ]
    private static let containerMessageHints = ["沙盒", "免JIT", "容器"]

    static func buildSnapshot(logs: [SystemLogEntry], filter: LogFilter, query rawQuery: String) -> LogSnapshot {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasQuery = !query.isEmpty
        var snap = LogSnapshot()
        snap.total = logs.count

        for entry in logs {
            let isCert = certTagHints.contains(where: { entry.tag.contains($0) })
                || certMessageHints.contains(where: { entry.message.contains($0) })
            let isContainer = containerTagHints.contains(where: { entry.tag.contains($0) })
                || containerMessageHints.contains(where: { entry.message.contains($0) })
            let isError = entry.level == .error || entry.level == .crash || entry.level == .warn

            if isCert { snap.cert += 1 }
            if isContainer { snap.container += 1 }
            if isError { snap.errors += 1 }

            switch filter {
            case .all:
                break
            case .cert:
                if !isCert { continue }
            case .container:
                if !isContainer { continue }
            case .errors:
                if !isError { continue }
            }

            if hasQuery,
               !(entry.message.localizedCaseInsensitiveContains(query)
                 || entry.tag.localizedCaseInsensitiveContains(query)) {
                continue
            }
            snap.visible.append(entry)
        }
        return snap
    }

    private func count(for filter: LogFilter, in snap: LogSnapshot) -> Int {
        switch filter {
        case .all: return snap.total
        case .cert: return snap.cert
        case .container: return snap.container
        case .errors: return snap.errors
        }
    }

    /// 防抖重建：日志高频追加时不至于每来一条就全量重扫
    private func scheduleRebuild(immediate: Bool = false) {
        rebuildWorkItem?.cancel()
        let item = DispatchWorkItem {
            snapshot = Self.buildSnapshot(
                logs: logManager.logs,
                filter: selectedFilter,
                query: searchText
            )
        }
        rebuildWorkItem = item
        if immediate {
            DispatchQueue.main.async(execute: item)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: item)
        }
    }

    // MARK: - 视觉常量

    private var pageBackground: Color { Color(.systemGroupedBackground) }
    private var cardBackground: Color { Color(.secondarySystemGroupedBackground) }
    private var hairline: Color { Color.primary.opacity(0.06) }

    // MARK: - Body

    public var body: some View {
        VStack(spacing: 12) {
            headerCard
                .padding(.horizontal, 16)
                .padding(.top, 12)

            if logManager.hasLastCrash, let crashText = logManager.lastCrashDetails {
                crashNotice(crashText)
                    .padding(.horizontal, 16)
            }

            logPanel
        }
        .background(pageBackground)
        .navigationTitle("系统运行日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        copyToClipboard(logManager.getExportText(), confirmation: "已复制全部日志")
                    } label: {
                        Label("复制全部日志", systemImage: "doc.on.doc")
                    }

                    Button(action: exportLogsToFile) {
                        Label("导出日志", systemImage: "square.and.arrow.up")
                    }

                    Button {
                        copyToClipboard(logManager.generateFullDiagnosticReport(), confirmation: "已复制诊断报告")
                    } label: {
                        Label("复制诊断报告", systemImage: "stethoscope")
                    }

                    Button {
                        showingBugReportSheet = true
                    } label: {
                        Label("反馈问题", systemImage: "ladybug")
                    }

                    Divider()

                    Button(role: .destructive) {
                        showingClearConfirm = true
                    } label: {
                        Label("清空日志", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("日志操作")
            }
        }
        .onAppear {
            lastObservedCount = logManager.logs.count
            scheduleRebuild(immediate: true)
        }
        .onDisappear {
            rebuildWorkItem?.cancel()
        }
        .onChange(of: logManager.logs.count) { newCount in
            let delta = newCount - lastObservedCount
            lastObservedCount = newCount
            if isFollowingLatest {
                pendingNewCount = 0
            } else if delta > 0 {
                pendingNewCount += delta
            }
            scheduleRebuild()
        }
        .onChange(of: searchText) { _ in
            scheduleRebuild()
        }
        .onChange(of: selectedFilter) { _ in
            scheduleRebuild()
        }
        .sheet(isPresented: $showingBugReportSheet) {
            BugReportSheetView()
        }
        .sheet(isPresented: $showingCrashDetail) {
            LogTextDetailSheet(
                title: "崩溃详情",
                subtitle: logManager.lastCrashDetails.map { Self.firstLine($0) },
                text: logManager.lastCrashDetails ?? "",
                copyLabel: "复制崩溃日志",
                onCopy: { copyToClipboard($0, confirmation: $1) },
                onShare: shareText
            )
        }
        .sheet(item: $selectedLogDetail) { entry in
            LogDetailSheet(
                entry: entry,
                onCopy: { copyToClipboard($0, confirmation: $1) },
                onShare: shareText,
                onFilterByTag: { tag in
                    selectedLogDetail = nil
                    selectedFilter = .all
                    searchText = tag
                }
            )
        }
        .gnoixConfirmationDialog(
            "清空系统日志？",
            isPresented: $showingClearConfirm,
            message: "将删除本地运行日志与历史崩溃记录。",
            headerIcon: "trash.fill",
            headerTint: .red,
            cancelTitle: "取消"
        ) {
            [
                GnoixConfirmationItem(
                    title: "清空日志",
                    icon: "trash.fill",
                    role: .destructive
                ) {
                    logManager.clearLogs()
                    pendingNewCount = 0
                    scheduleRebuild(immediate: true)
                }
            ]
        }
        .overlay(alignment: .top) {
            if let copyNotice {
                Text(copyNotice)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(hairline, lineWidth: 0.5))
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                            withAnimation(.easeOut(duration: 0.2)) { self.copyNotice = nil }
                        }
                    }
            }
        }
        .animation(.easeOut(duration: 0.2), value: copyNotice)
    }

    // MARK: - 顶部信息卡（标题 / 统计 / 搜索 / 筛选）

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.secondary.opacity(0.12))
                        .frame(width: 32, height: 32)
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("运行日志")
                        .font(.headline)
                    // 体积走 Manager 内的 TTL 缓存，避免每帧同步磁盘 stat
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        Text("共 \(snapshot.total) 条 · \(logManager.getLogFileSizeDescription())")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                // 真实活跃度：反映最后一条日志距今多久，而不是永远亮着的"实时"假标签
                TimelineView(.periodic(from: .now, by: 5)) { _ in
                    activityBadge
                }
            }

            searchField

            filterChips
        }
        .padding(14)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(hairline, lineWidth: 0.5)
        )
    }

    private var activityBadge: some View {
        let last = logManager.logs.last?.timestamp
        let age = last.map { Date().timeIntervalSince($0) } ?? .greatestFiniteMagnitude
        let (text, tint): (String, Color) = {
            guard last != nil else { return ("无日志", .secondary) }
            switch age {
            case ..<60: return ("刚刚", .green)
            case ..<600: return ("\(Int(age / 60)) 分钟前", .orange)
            case ..<3600: return ("\(Int(age / 60)) 分钟前", .secondary)
            default: return ("\(Int(age / 3600)) 小时前", .secondary)
            }
        }()

        return HStack(spacing: 5) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.1), in: Capsule())
        .accessibilityLabel("最后一条日志：\(text)")
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("搜索日志内容或模块", text: $searchText)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { dismissKeyboard() }

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LogFilter.allCases) { filter in
                    let isSelected = filter == selectedFilter
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            selectedFilter = filter
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(filter.rawValue)
                            Text("\(count(for: filter, in: snapshot))")
                                .font(.caption2.weight(.semibold))
                                .opacity(isSelected ? 0.85 : 0.55)
                        }
                        .font(.footnote.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            isSelected
                                ? AnyShapeStyle(Color.accentColor)
                                : AnyShapeStyle(Color(.tertiarySystemFill)),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 1)
            // 动态字体放大后胶囊会变高，必须让 ScrollView 跟随内容撑开，否则会被裁切
            .fixedSize(horizontal: false, vertical: true)
        }
        .fixedSize(horizontal: false, vertical: true)
        // 右侧渐隐：提示"还能继续滑动"，避免第 4 个胶囊像是被切掉
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: 0.94),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
    }

    // MARK: - 崩溃提示（整条可点，进入完整崩溃详情）

    private func crashNotice(_ crashText: String) -> some View {
        Button {
            showingCrashDetail = true
        } label: {
            HStack(alignment: .top, spacing: 11) {
                ZStack {
                    Circle()
                        .fill(Color.red.opacity(0.12))
                        .frame(width: 30, height: 30)
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.red)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("上次运行异常退出")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(Self.crashSummary(crashText))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .lineSpacing(1)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                HStack(spacing: 4) {
                    Text("查看")
                        .font(.caption.weight(.semibold))
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                }
                .fixedSize()
                .foregroundStyle(.red)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.red.opacity(0.12), in: Capsule())
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.red.opacity(0.18), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .accessibilityHint("查看完整崩溃日志")
    }

    // MARK: - 日志面板

    @ViewBuilder
    private var logPanel: some View {
        if snapshot.visible.isEmpty {
            emptyState
            Spacer(minLength: 0)
        } else if snapshot.visible.count <= Self.inlineRowThreshold {
            logCard {
                LazyVStack(spacing: 0) {
                    logRows
                }
                .padding(.vertical, 2)
            }
            Spacer(minLength: 0)
        } else {
            GeometryReader { outer in
                ScrollViewReader { proxy in
                    logCard {
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                logRows
                                // 底部哨兵：让「跳到最新」停在悬浮按钮上方的空白处
                                Color.clear
                                    .frame(height: 20)
                                    .id(Self.bottomSentinelID)
                            }
                            .padding(.top, 2)
                            .background(
                                GeometryReader { inner in
                                    Color.clear.preference(
                                        key: LogContentBottomKey.self,
                                        value: inner.frame(in: .named(Self.scrollSpace)).maxY
                                    )
                                }
                            )
                        }
                        .coordinateSpace(name: Self.scrollSpace)
                        // 顶部淡出只作用于滚动内容（先 mask 再铺底色），卡片描边与圆角保持完整
                        .mask(
                            VStack(spacing: 0) {
                                LinearGradient(
                                    colors: [.clear, .black],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                                .frame(height: 16)
                                Rectangle().fill(.black)
                            }
                        )
                        .scrollDismissesKeyboard(.interactively)
                        // 用 safeAreaInset 而非 overlay：气泡占独立区域，内容自动让位，绝不遮挡日志
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            if !isFollowingLatest {
                                HStack {
                                    Spacer(minLength: 0)
                                    followControl(proxy: proxy)
                                }
                                .padding(.trailing, 22)
                                .padding(.bottom, 10)
                            }
                        }
                        .onPreferenceChange(LogContentBottomKey.self) { contentBottom in
                            // 仅写入度量容器，不触碰 @State，避免滚动时逐帧重绘
                            scrollMetrics.contentBottom = contentBottom
                        }
                        // 唯一可靠的"离开底部"信号是用户自己的手势；
                        // 不能拿内容高度判断——LazyVStack 懒测量，新日志追加就会让高度暴涨
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 10)
                                .onChanged { value in
                                    if value.translation.height > 10, isFollowingLatest {
                                        isFollowingLatest = false
                                    }
                                }
                                .onEnded { _ in
                                    let distance = scrollMetrics.contentBottom - outer.size.height
                                    if distance <= 40, !isFollowingLatest {
                                        isFollowingLatest = true
                                        pendingNewCount = 0
                                    }
                                }
                        )
                    }
                    .onChange(of: snapshot.visible.count) { _ in
                        guard isFollowingLatest else { return }
                        // 跟随模式下瞬时贴底，避免高频追加时动画抖动
                        proxy.scrollTo(Self.bottomSentinelID, anchor: .bottom)
                    }
                    .onAppear {
                        isFollowingLatest = true
                        DispatchQueue.main.async {
                            proxy.scrollTo(Self.bottomSentinelID, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }

    /// 顶部/底部悬浮控件：跟随中不显示；上滑暂停后显示回到底部或"N 条新日志"
    @ViewBuilder
    private func followControl(proxy: ScrollViewProxy) -> some View {
        if !isFollowingLatest {
            Button {
                pendingNewCount = 0
                isFollowingLatest = true
                withAnimation(.easeOut(duration: 0.25)) {
                    proxy.scrollTo(Self.bottomSentinelID, anchor: .bottom)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 11, weight: .bold))
                    if pendingNewCount > 0 {
                        Text("\(pendingNewCount) 条新日志")
                            .font(.caption.weight(.semibold))
                    }
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, pendingNewCount > 0 ? 12 : 0)
                .frame(minWidth: 36, minHeight: 36)
                .background(cardBackground, in: Capsule())
                .overlay(Capsule().strokeBorder(hairline, lineWidth: 0.5))
                .shadow(color: Color.black.opacity(0.12), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(pendingNewCount > 0 ? "\(pendingNewCount) 条新日志，回到最新" : "回到最新")
        }
    }

    @ViewBuilder
    private var logRows: some View {
        ForEach(Array(snapshot.visible.enumerated()), id: \.element.id) { index, entry in
            Button {
                selectedLogDetail = entry
            } label: {
                logRow(entry, isLast: index == snapshot.visible.count - 1)
            }
            .buttonStyle(.plain)
            .id(entry.id)
            .contextMenu {
                Button {
                    copyToClipboard(entry.exportLine, confirmation: "已复制日志条目")
                } label: {
                    Label("复制本条", systemImage: "doc.on.doc")
                }
                Button {
                    selectedFilter = .all
                    searchText = entry.tag
                } label: {
                    Label("只看 \(entry.tag)", systemImage: "line.3.horizontal.decrease.circle")
                }
                Button {
                    shareText(entry.exportLine)
                } label: {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
            }
        }
    }

    /// 统一的卡片外形（底色 / 圆角 / 描边），滚动与否都套同一层壳
    private func logCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .background(cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(hairline, lineWidth: 0.5)
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: searchText.isEmpty ? "text.alignleft" : "magnifyingglass")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.tertiary)
            Text(searchText.isEmpty ? "暂无系统日志" : "没有匹配的日志")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Text(searchText.isEmpty ? "应用运行时会在这里记录诊断信息。" : "试试其他关键词，或切换筛选条件。")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
        .frame(maxWidth: .infinity)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(hairline, lineWidth: 0.5)
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    // MARK: - 单行日志

    private func logRow(_ entry: SystemLogEntry, isLast: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            // 等级色条
            Rectangle()
                .fill(levelColor(entry.level).opacity(entry.level == .info ? 0.45 : 0.85))
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Text(entry.level.label)
                        .font(.caption2.weight(.bold).monospaced())
                        .foregroundStyle(levelColor(entry.level))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(levelColor(entry.level).opacity(0.13), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .fixedSize()

                    Text(entry.tag)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)

                    Spacer(minLength: 6)

                    Text(timeText(entry))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .fixedSize()
                }

                Text(entry.message)
                    .font(.footnote.monospaced())
                    .foregroundStyle(entry.level == .crash ? Color.red : Color.primary)
                    .lineSpacing(2)
                    .lineLimit(6)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 11)
            .padding(.trailing, 13)
            .padding(.vertical, 9)
        }
        .background(entry.level == .crash ? Color.red.opacity(0.06) : Color.clear)
        .overlay(alignment: .bottom) {
            if !isLast {
                Rectangle()
                    .fill(hairline)
                    .frame(height: 0.5)
                    .padding(.leading, 14)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.level.label)，\(entry.tag)，\(timeText(entry))，\(entry.message)")
    }

    // MARK: - 工具

    private static let bottomSentinelID = "gnoix.systemlog.bottom"
    private static let scrollSpace = "gnoix.systemlog.scroll"
    /// 少于此条数时不启用滚动，卡片按内容收缩
    private static let inlineRowThreshold = 8

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private static let dayTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm"
        return df
    }()

    private func timeText(_ entry: SystemLogEntry) -> String {
        if Calendar.current.isDateInToday(entry.timestamp) {
            return Self.timeFormatter.string(from: entry.timestamp)
        }
        return Self.dayTimeFormatter.string(from: entry.timestamp)
    }

    /// 崩溃摘要：取首行并去掉等级 emoji，避免与标题图标重复
    private static func crashSummary(_ text: String) -> String {
        let stripped = firstLine(text)
            .replacingOccurrences(of: "💥", with: "")
            .replacingOccurrences(of: "🚨", with: "")
            .trimmingCharacters(in: .whitespaces)
        return stripped.isEmpty ? firstLine(text) : stripped
    }

    private static func firstLine(_ text: String) -> String {
        text.components(separatedBy: "\n").first ?? text
    }

    private func levelColor(_ level: SystemLogLevel) -> Color {
        switch level {
        case .info: return .secondary
        case .warn: return .orange
        case .error: return .red
        // 紫色在深色背景下偏暗，用自适应色保证两种模式下色条都能看清
        case .crash: return Color(UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(red: 0.78, green: 0.56, blue: 1.0, alpha: 1)
                : UIColor.systemPurple
        })
        }
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil, from: nil, for: nil
        )
    }

    private func copyToClipboard(_ text: String, confirmation: String) {
        UIPasteboard.general.string = text
        copyNotice = confirmation
    }

    private func shareText(_ text: String) {
        let activity = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        present(activity)
    }

    private func exportLogsToFile() {
        let text = logManager.getExportText()
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Gnoix_System_Logs_\(Int(Date().timeIntervalSince1970)).txt")
        do {
            try text.write(to: fileURL, atomically: true, encoding: .utf8)
            let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
            present(activity)
        } catch {
            NSLog("[SystemLogView] Failed to export logs: %@", error.localizedDescription)
        }
    }

    private func present(_ activity: UIActivityViewController) {
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
           let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController {
            var presenter = root
            while let presented = presenter.presentedViewController { presenter = presented }
            if let popover = activity.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
            presenter.present(activity, animated: true)
        }
    }
}

// MARK: - 滚动度量

/// 引用类型：滚动过程中频繁写入，但不应触发 SwiftUI 状态更新
private final class LogScrollMetrics {
    var contentBottom: CGFloat = 0
}

// MARK: - 滚动位置偏好

private struct LogContentBottomKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - 日志详情

private struct LogDetailSheet: View {
    let entry: SystemLogEntry
    let onCopy: (String, String) -> Void
    let onShare: (String) -> Void
    let onFilterByTag: (String) -> Void

    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        Text(entry.level.label)
                            .font(.caption2.weight(.bold).monospaced())
                            .foregroundStyle(levelColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(levelColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 5, style: .continuous))

                        Text(entry.tag)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Spacer(minLength: 0)
                    }

                    Text(entry.formattedDate)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)

                    Rectangle()
                        .fill(Color.primary.opacity(0.06))
                        .frame(height: 0.5)

                    Text(entry.message)
                        .font(.footnote.monospaced())
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        onFilterByTag(entry.tag)
                    } label: {
                        Label("只看 \(entry.tag)", systemImage: "line.3.horizontal.decrease.circle")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("日志详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { presentationMode.wrappedValue.dismiss() }
                        .font(.body.weight(.semibold))
                }
                ToolbarItem(placement: .navigationBarLeading) {
                    HStack(spacing: 16) {
                        Button {
                            onShare(entry.exportLine)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("分享日志")

                        Button {
                            onCopy(entry.exportLine, "已复制日志条目")
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .accessibilityLabel("复制日志条目")
                    }
                }
            }
        }
    }

    private var levelColor: Color {
        switch entry.level {
        case .info: return .secondary
        case .warn: return .orange
        case .error: return .red
        case .crash: return .purple
        }
    }
}

// MARK: - 纯文本详情（崩溃日志等）

private struct LogTextDetailSheet: View {
    let title: String
    let subtitle: String?
    let text: String
    let copyLabel: String
    let onCopy: (String, String) -> Void
    let onShare: (String) -> Void

    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Rectangle()
                            .fill(Color.primary.opacity(0.06))
                            .frame(height: 0.5)
                    }

                    Text(text)
                        .font(.caption.monospaced())
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { presentationMode.wrappedValue.dismiss() }
                        .font(.body.weight(.semibold))
                }
                ToolbarItem(placement: .navigationBarLeading) {
                    HStack(spacing: 16) {
                        Button {
                            onShare(text)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("分享")

                        Button {
                            onCopy(text, "已复制")
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .accessibilityLabel(copyLabel)
                    }
                }
            }
        }
    }
}
