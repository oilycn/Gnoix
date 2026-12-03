import SwiftUI
import GnoixPluginKit
import WebKit

struct CustomWebView: View {
    @EnvironmentObject var themeManager: ThemeManager
    @EnvironmentObject var preferencesManager: UserPreferencesManager
    @StateObject private var webController = WebPlayerNavigationController()
    @State private var selectedWebPage: CustomWebPage?
    @State private var showingAddWebPage = false
    @State private var isFullscreen = false

    private var effectiveSelectedPage: CustomWebPage? {
        if let selected = selectedWebPage,
           preferencesManager.enabledCustomWebPages.contains(where: { $0.id == selected.id }) {
            return selected
        }
        return preferencesManager.selectedCustomWebPage ?? preferencesManager.enabledCustomWebPages.first
    }
    
    var body: some View {
        ZStack {
            themeManager.getBackgroundColor()
                .ignoresSafeArea()

            if preferencesManager.enabledCustomWebPages.isEmpty {
                // 空状态
                emptyStateView
            } else if let selectedPage = effectiveSelectedPage {
                // 纯净展示网页内容：保留状态栏，网页在状态栏下方起始
                ZStack(alignment: .top) {
                    WebPlayerView(
                        url: selectedPage.url,
                        isFullscreen: false,
                        controller: webController
                    )
                    .id(selectedPage.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea(edges: .bottom)

                    if webController.isLoading {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: themeManager.getAccentColor()))
                            .padding(.top, 36)
                    }

                    if let error = webController.errorMessage {
                        VStack(spacing: 8) {
                            Text(error)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(.white)
                            Button("点击重试") {
                                webController.reload()
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.25))
                            .clipShape(Capsule())
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(Color.black.opacity(0.8))
                        .cornerRadius(12)
                        .padding(.top, 36)
                    }

                    // 可拖拽边缘吸附悬浮控制器（提供返回、刷新、换页与全屏切换，彻底解决网页卡死无法操作问题）
                    CustomWebFloatingControl(
                        isFullscreen: isFullscreen,
                        canGoBack: webController.canGoBack,
                        isLoading: webController.isLoading,
                        reduceTransparency: preferencesManager.shouldReduceTransparency,
                        accentColor: themeManager.getAccentColor(),
                        pages: preferencesManager.enabledCustomWebPages,
                        selectedPage: selectedPage,
                        onToggleFullscreen: {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                isFullscreen.toggle()
                            }
                        },
                        onGoBack: {
                            webController.goBack()
                        },
                        onReload: {
                            webController.reload()
                        },
                        onSelectPage: { page in
                            selectPage(page)
                        }
                    )
                }
            } else if let fallback = preferencesManager.enabledCustomWebPages.first {
                WebPlayerView(
                    url: fallback.url,
                    isFullscreen: false,
                    controller: webController
                )
                .id(fallback.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(edges: .bottom)
            } else {
                emptyStateView
            }
        }
        .statusBarHidden(false)
        .sheet(isPresented: $showingAddWebPage) {
            AddCustomWebPageView()
        }
        .onAppear {
            if selectedWebPage == nil {
                selectedWebPage = preferencesManager.selectedCustomWebPage ?? preferencesManager.enabledCustomWebPages.first
                if let page = selectedWebPage, preferencesManager.preferences.selectedCustomWebPageId != page.id {
                    preferencesManager.setSelectedCustomWebPageId(page.id)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("SwitchToCustomPage"))) { notification in
            if let page = notification.object as? CustomWebPage, selectedWebPage?.id != page.id {
                selectedWebPage = page
                if preferencesManager.preferences.selectedCustomWebPageId != page.id {
                    preferencesManager.setSelectedCustomWebPageId(page.id)
                }
            }
        }
        .onChange(of: preferencesManager.enabledCustomWebPages) { pages in
            // 如果当前选中的页面被删除或禁用，选择第一个可用的
            if let selected = selectedWebPage,
               !pages.contains(where: { $0.id == selected.id }) {
                withAnimation(.easeInOut(duration: 0.25)) {
                    selectedWebPage = pages.first
                }
            } else if selectedWebPage == nil && !pages.isEmpty {
                // 新添加页面时，立即选中最新添加的页面（通常是最后一个）
                withAnimation(.easeInOut(duration: 0.25)) {
                    selectedWebPage = pages.last
                }
            }
        }
    }

    private func setFullscreen(_ fullscreen: Bool) {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            isFullscreen = fullscreen
        }
        NotificationCenter.default.post(
            name: NSNotification.Name("CustomWebFullscreenChanged"),
            object: fullscreen
        )
    }

    private func selectPage(_ page: CustomWebPage) {
        withAnimation(.easeInOut(duration: 0.25)) {
            selectedWebPage = page
        }
        preferencesManager.setSelectedCustomWebPageId(page.id)
        NotificationCenter.default.post(
            name: NSNotification.Name("SwitchToCustomPage"),
            object: page
        )
    }
    
    // MARK: - Empty State View
    private var emptyStateView: some View {
        VStack(spacing: 24) {
            Image(systemName: "globe.badge.chevron.backward")
                .font(.system(size: 60))
                .foregroundColor(.secondary)
            
            VStack(spacing: 12) {
                Text("暂无自定义页面")
                    .font(.title2)
                    .fontWeight(.semibold)
                
                Text("点击右上角的 + 按钮添加您的第一个自定义web页面")
                    .font(.body)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            
            Button(action: {
                showingAddWebPage = true
            }) {
                HStack {
                    Image(systemName: "plus.circle.fill")
                    Text("添加自定义页面")
                        .fontWeight(.medium)
                }
                .foregroundColor(.white)
                .padding(.vertical, 12)
                .padding(.horizontal, 24)
                .background(themeManager.getAccentColor())
                .cornerRadius(25)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    
    // MARK: - Page Selector
    private var pageSelector: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(preferencesManager.enabledCustomWebPages) { page in
                        let isSelected = effectiveSelectedPage?.id == page.id
                        Button(action: {
                            selectPage(page)
                        }) {
                            Text(page.name)
                                .font(.caption)
                                .fontWeight(isSelected ? .semibold : .medium)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(
                                    isSelected
                                        ? AnyShapeStyle(themeManager.getAccentColor())
                                        : AnyShapeStyle(Color.secondary.opacity(0.16))
                                )
                                .foregroundColor(isSelected ? .white : .primary)
                                .clipShape(Capsule())
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            Divider()
        }
        .background(
            Group {
                if preferencesManager.shouldReduceTransparency {
                    themeManager.getBackgroundColor().opacity(0.95)
                } else {
                    Color.clear.background(.ultraThinMaterial)
                }
            }
        )
    }
}

// MARK: - Draggable Edge-Snapping Floating Web Control
private struct CustomWebFloatingControl: View {
    let isFullscreen: Bool
    let canGoBack: Bool
    let isLoading: Bool
    let reduceTransparency: Bool
    let accentColor: Color
    let pages: [CustomWebPage]
    let selectedPage: CustomWebPage
    let onToggleFullscreen: () -> Void
    let onGoBack: () -> Void
    let onReload: () -> Void
    let onSelectPage: (CustomWebPage) -> Void

    @State private var position: CGPoint?
    @State private var dragStartPosition: CGPoint?
    @State private var isExpanded: Bool = false
    @State private var isDimmed: Bool = false
    @State private var fadeWorkItem: DispatchWorkItem?

    var body: some View {
        GeometryReader { geometry in
            let safeInsets = geometry.safeAreaInsets
            let bounds = geometry.size
            let defaultPoint = defaultAnchorPoint(in: bounds, safeInsets: safeInsets)
            let activePoint = clampedPoint(position ?? defaultPoint, in: bounds, safeInsets: safeInsets)
            let isDockedRight = activePoint.x >= bounds.width * 0.5

            HStack(spacing: 8) {
                if isExpanded && isDockedRight {
                    quickActionsBar
                }

                primaryCapsule(isDockedRight: isDockedRight)

                if isExpanded && !isDockedRight {
                    quickActionsBar
                }
            }
            .position(x: expandedAdjustedX(activePoint.x, in: bounds, isDockedRight: isDockedRight), y: activePoint.y)
            .opacity(isDimmed && !isExpanded ? (isFullscreen ? 0.52 : 0.65) : 1.0)
            .animation(.easeInOut(duration: 0.25), value: isDimmed)
            .animation(.spring(response: 0.28, dampingFraction: 0.84), value: isExpanded)
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        resetIdleTimer()
                        if dragStartPosition == nil {
                            dragStartPosition = activePoint
                        }
                        if let start = dragStartPosition {
                            let next = CGPoint(
                                x: start.x + value.translation.width,
                                y: start.y + value.translation.height
                            )
                            position = clampedPoint(next, in: bounds, safeInsets: safeInsets)
                        }
                    }
                    .onEnded { _ in
                        dragStartPosition = nil
                        if let current = position {
                            let edgeMargin: CGFloat = isFullscreen ? 64 : 28
                            let snappedX: CGFloat = current.x >= bounds.width * 0.5
                                ? bounds.width - max(safeInsets.trailing, 8) - edgeMargin
                                : max(safeInsets.leading, 8) + edgeMargin
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                                position = clampedPoint(
                                    CGPoint(x: snappedX, y: current.y),
                                    in: bounds,
                                    safeInsets: safeInsets
                                )
                            }
                        }
                        scheduleIdleFade()
                    }
            )
            .onAppear {
                if position == nil {
                    position = defaultPoint
                }
                scheduleIdleFade()
            }
            .onChange(of: isFullscreen) { fullscreen in
                withAnimation(.easeInOut(duration: 0.2)) {
                    if !fullscreen {
                        isExpanded = false
                    }
                }
                resetIdleTimer()
                scheduleIdleFade()
            }
        }
    }

    private func primaryCapsule(isDockedRight: Bool) -> some View {
        HStack(spacing: 0) {
            if isFullscreen {
                // 全屏模式下：主按钮一键退出全屏，附带展开工具栏开关
                Button(action: {
                    resetIdleTimer()
                    isExpanded = false
                    onToggleFullscreen()
                }) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: 13, weight: .semibold))
                        Text("退出全屏")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(.primary)
                    .padding(.horizontal, 12)
                    .frame(height: 38)
                }
                .buttonStyle(.plain)

                Divider()
                    .frame(height: 18)

                Button(action: {
                    resetIdleTimer()
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                        isExpanded.toggle()
                    }
                    scheduleIdleFade()
                }) {
                    Image(systemName: isExpanded ? "xmark" : "ellipsis")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 34, height: 38)
                }
                .buttonStyle(.plain)
            } else {
                // 正常模式下：紧凑悬浮球，点击切换全屏 / 长按或右侧可拖拽
                Button(action: {
                    resetIdleTimer()
                    onToggleFullscreen()
                }) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
            }
        }
        .background(floatingBackgroundShape(isPill: isFullscreen))
        .overlay(
            floatingBorderShape(isPill: isFullscreen)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 3)
    }

    private var quickActionsBar: some View {
        HStack(spacing: 4) {
            Button(action: {
                resetIdleTimer()
                onGoBack()
                scheduleIdleFade()
            }) {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(canGoBack ? .primary : .secondary.opacity(0.45))
                    .frame(width: 34, height: 36)
            }
            .disabled(!canGoBack)
            .buttonStyle(.plain)

            Button(action: {
                resetIdleTimer()
                onReload()
                scheduleIdleFade()
            }) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 34, height: 36)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(width: 34, height: 36)
                }
            }
            .buttonStyle(.plain)

            if pages.count > 1 {
                Menu {
                    ForEach(pages) { page in
                        Button {
                            onSelectPage(page)
                        } label: {
                            HStack {
                                Text(page.name)
                                if page.id == selectedPage.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "square.stack")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(accentColor)
                        .frame(width: 34, height: 36)
                }
            }
        }
        .padding(.horizontal, 6)
        .background(floatingBackgroundShape(isPill: true))
        .overlay(floatingBorderShape(isPill: true))
        .shadow(color: Color.black.opacity(0.16), radius: 6, x: 0, y: 2)
        .transition(.scale(scale: 0.9).combined(with: .opacity))
    }

    @ViewBuilder
    private func floatingBackgroundShape(isPill: Bool) -> some View {
        if isPill {
            Capsule()
                .fill(
                    reduceTransparency
                    ? AnyShapeStyle(Color(UIColor.secondarySystemBackground).opacity(0.95))
                    : AnyShapeStyle(.ultraThinMaterial)
                )
        } else {
            Circle()
                .fill(
                    reduceTransparency
                    ? AnyShapeStyle(Color(UIColor.secondarySystemBackground).opacity(0.95))
                    : AnyShapeStyle(.ultraThinMaterial)
                )
        }
    }

    @ViewBuilder
    private func floatingBorderShape(isPill: Bool) -> some View {
        if isPill {
            Capsule()
                .stroke(Color.primary.opacity(0.14), lineWidth: 0.8)
        } else {
            Circle()
                .stroke(Color.primary.opacity(0.14), lineWidth: 0.8)
        }
    }

    private func defaultAnchorPoint(in bounds: CGSize, safeInsets: EdgeInsets) -> CGPoint {
        let edgeMargin: CGFloat = isFullscreen ? 64 : 30
        let rightX = max(edgeMargin, bounds.width - max(safeInsets.trailing, 8) - edgeMargin)
        let bottomY = max(60, bounds.height - safeInsets.bottom - 34)
        return CGPoint(x: rightX, y: bottomY)
    }

    private func clampedPoint(_ point: CGPoint, in bounds: CGSize, safeInsets: EdgeInsets) -> CGPoint {
        let horizontalMargin: CGFloat = isFullscreen ? 64 : 28
        let minX = max(safeInsets.leading, 8) + horizontalMargin
        let maxX = max(minX, bounds.width - max(safeInsets.trailing, 8) - horizontalMargin)
        let minY = safeInsets.top + 24
        let maxY = max(minY, bounds.height - safeInsets.bottom - 24)
        return CGPoint(
            x: min(max(point.x, minX), maxX),
            y: min(max(point.y, minY), maxY)
        )
    }

    private func expandedAdjustedX(_ centerX: CGFloat, in bounds: CGSize, isDockedRight: Bool) -> CGFloat {
        guard isExpanded else { return centerX }
        let shift: CGFloat = pages.count > 1 ? 58 : 42
        if isDockedRight {
            return max(90, centerX - shift)
        } else {
            return min(bounds.width - 90, centerX + shift)
        }
    }

    private func resetIdleTimer() {
        fadeWorkItem?.cancel()
        if isDimmed {
            isDimmed = false
        }
    }

    private func scheduleIdleFade() {
        fadeWorkItem?.cancel()
        let item = DispatchWorkItem {
            isDimmed = true
        }
        fadeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: item)
    }
}

// MARK: - Add Custom Web Page View
struct AddCustomWebPageView: View {
    @EnvironmentObject var themeManager: ThemeManager
    @EnvironmentObject var preferencesManager: UserPreferencesManager
    @Environment(\.presentationMode) var presentationMode
    
    @State private var name = ""
    @State private var url = ""
    @State private var showingAlert = false
    @State private var alertMessage = ""
    
    private let presets = [
        ("哔哩哔哩", "https://m.bilibili.com"),
        ("YouTube", "https://m.youtube.com"),
        ("爱奇艺", "https://m.iqiyi.com"),
        ("腾讯视频", "https://m.v.qq.com")
    ]
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(spacing: 0) {
                        HStack {
                            Text("名称")
                                .font(.system(size: 15))
                                .frame(width: 50, alignment: .leading)
                            TextField("页面名称", text: $name)
                                .font(.system(size: 15))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                        
                        Divider().padding(.leading, 16)
                        
                        HStack {
                            Text("URL")
                                .font(.system(size: 15))
                                .frame(width: 50, alignment: .leading)
                            TextField("https://...", text: $url)
                                .font(.system(size: 14, design: .monospaced))
                                .keyboardType(.URL)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                    }
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(14)
                    
                    VStack(alignment: .leading, spacing: 10) {
                        Text("快捷预设")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 4)
                        
                        HStack(spacing: 8) {
                            ForEach(presets, id: \.0) { item in
                                Button(action: {
                                    self.name = item.0
                                    self.url = item.1
                                }) {
                                    Text(item.0)
                                        .font(.system(size: 13, weight: .medium))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(Color(UIColor.secondarySystemGroupedBackground))
                                        .foregroundColor(name == item.0 ? .accentColor : .primary)
                                        .cornerRadius(8)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("添加页面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
                
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") {
                        saveWebPage()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || url.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .alert("提示", isPresented: $showingAlert) {
            Button("确定") { }
        } message: {
            Text(alertMessage)
        }
    }
    
    // MARK: - Save Web Page
    private func saveWebPage() {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let _ = URL(string: trimmedURL) else {
            alertMessage = "请输入有效的URL地址"
            showingAlert = true
            return
        }
        
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingPages = preferencesManager.preferences.customWebPages
        if existingPages.contains(where: { $0.name == trimmedName }) {
            alertMessage = "已存在相同名称的页面"
            showingAlert = true
            return
        }
        
        if existingPages.contains(where: { $0.url == trimmedURL }) {
            alertMessage = "已存在相同URL的页面"
            showingAlert = true
            return
        }
        
        let newWebPage = CustomWebPage(name: trimmedName, url: trimmedURL)
        preferencesManager.addCustomWebPage(newWebPage)
        presentationMode.wrappedValue.dismiss()
    }
}

#Preview {
    CustomWebView()
        .environmentObject(ThemeManager())
        .environmentObject(UserPreferencesManager())
}
