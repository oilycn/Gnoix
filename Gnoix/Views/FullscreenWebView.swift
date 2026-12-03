import SwiftUI
import GnoixPluginKit
import WebKit

struct FullscreenWebView: View {
    let webPage: CustomWebPage
    @Binding var isPresented: Bool
    @EnvironmentObject var themeManager: ThemeManager
    @EnvironmentObject var preferencesManager: UserPreferencesManager
    
    @State private var buttonOpacity: Double = 1.0
    @State private var fadeTimer: Timer?
    @State private var floatingPosition: CGPoint?
    @State private var dragStartPosition: CGPoint?
    
    var body: some View {
        ZStack {
            // 真正全屏的WebView - 覆盖整个屏幕包括安全区域
            FullscreenWebPlayerView(url: webPage.url)
                .ignoresSafeArea(.all, edges: .all)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            
            // 退出按钮 - 安全区域内可拖拽悬浮胶囊（避开刘海/灵动岛触摸死区）
            GeometryReader { geometry in
                let bounds = geometry.size
                let safeInsets = geometry.safeAreaInsets
                let defaultPoint = CGPoint(
                    x: max(70, bounds.width - max(safeInsets.trailing, 8) - 62),
                    y: max(60, bounds.height - safeInsets.bottom - 40)
                )
                let activePoint = clampedPoint(floatingPosition ?? defaultPoint, in: bounds, safeInsets: safeInsets)

                Button(action: {
                    fadeTimer?.invalidate()
                    withAnimation(.easeInOut(duration: 0.25)) {
                        isPresented = false
                    }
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
                    .background(
                        Capsule()
                            .fill(
                                preferencesManager.shouldReduceTransparency
                                ? AnyShapeStyle(Color(UIColor.secondarySystemBackground).opacity(0.95))
                                : AnyShapeStyle(Material.ultraThin)
                            )
                    )
                    .overlay(
                        Capsule()
                            .stroke(Color.primary.opacity(0.15), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.22), radius: 6, x: 0, y: 2)
                }
                .buttonStyle(.plain)
                .opacity(buttonOpacity)
                .position(activePoint)
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            restoreButtonOpacity()
                            if dragStartPosition == nil {
                                dragStartPosition = activePoint
                            }
                            if let start = dragStartPosition {
                                let next = CGPoint(x: start.x + value.translation.width, y: start.y + value.translation.height)
                                floatingPosition = clampedPoint(next, in: bounds, safeInsets: safeInsets)
                            }
                        }
                        .onEnded { _ in
                            dragStartPosition = nil
                            if let current = floatingPosition {
                                let snappedX: CGFloat = current.x >= bounds.width * 0.5
                                    ? bounds.width - max(safeInsets.trailing, 8) - 62
                                    : max(safeInsets.leading, 8) + 62
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) {
                                    floatingPosition = clampedPoint(CGPoint(x: snappedX, y: current.y), in: bounds, safeInsets: safeInsets)
                                }
                            }
                        }
                )
            }
            .animation(.easeInOut(duration: 0.35), value: buttonOpacity)
        }
        .background(Color.black) // 确保背景是黑色
        .statusBarHidden(true) // 隐藏状态栏
        .navigationBarHidden(true) // 隐藏导航栏
        .onAppear {
            startFadeTimer()
        }
        .onDisappear {
            fadeTimer?.invalidate()
        }
    }

    private func clampedPoint(_ point: CGPoint, in bounds: CGSize, safeInsets: EdgeInsets) -> CGPoint {
        let minX = max(safeInsets.leading, 8) + 62
        let maxX = max(minX, bounds.width - max(safeInsets.trailing, 8) - 62)
        let minY = max(safeInsets.top, 0) + 28
        let maxY = max(minY, bounds.height - max(safeInsets.bottom, 0) - 28)
        return CGPoint(
            x: min(max(point.x, minX), maxX),
            y: min(max(point.y, minY), maxY)
        )
    }
    
    private func startFadeTimer() {
        // 取消之前的定时器
        fadeTimer?.invalidate()
        
        // 4秒后开始变淡，但保持可辨识
        fadeTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { _ in
            withAnimation(.easeInOut(duration: 0.8)) {
                buttonOpacity = 0.5
            }
        }
    }
    
    private func restoreButtonOpacity() {
        // 恢复完全不透明
        fadeTimer?.invalidate()
        withAnimation(.easeInOut(duration: 0.25)) {
            buttonOpacity = 1.0
        }
        // 重新开始计时
        startFadeTimer()
    }
}

struct FullscreenWebPlayerView: UIViewRepresentable {
    let url: String
    
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsPictureInPictureMediaPlayback = true
        
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.scrollView.isScrollEnabled = true
        webView.scrollView.bounces = false
        webView.allowsBackForwardNavigationGestures = true
        
        // 设置背景色为黑色
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.isOpaque = false
        
        // 确保WebView占满整个容器
        webView.translatesAutoresizingMaskIntoConstraints = false
        
        // 设置内容模式
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        
        if let validURL = context.coordinator.validateURL(url) {
            context.coordinator.lastRequestedURLString = url
            let request = URLRequest(url: validURL)
            webView.load(request)
        }
        
        return webView
    }
    
    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.lastRequestedURLString != url,
           let validURL = context.coordinator.validateURL(url) {
            context.coordinator.lastRequestedURLString = url
            uiView.load(URLRequest(url: validURL))
        }
        
        // 确保WebView始终占满容器
        uiView.scrollView.contentInsetAdjustmentBehavior = .never
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }
    
    class Coordinator: NSObject, WKNavigationDelegate {
        var lastRequestedURLString: String?

        func validateURL(_ urlString: String) -> URL? {
            let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let clean = (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")) ? trimmed : "https://" + trimmed
            return URL(string: clean)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 页面加载完成后，注入CSS来隐藏可能的边距
            let css = """
                body {
                    margin: 0 !important;
                    padding: 0 !important;
                    background-color: black !important;
                }
                * {
                    -webkit-user-select: none;
                    -webkit-touch-callout: none;
                }
            """
            
            let script = "var style = document.createElement('style'); style.innerHTML = '\(css)'; document.head.appendChild(style);"
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            print("WebView navigation failed: \(error.localizedDescription)")
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            webView.reload()
        }
    }
}

#Preview {
    FullscreenWebView(
        webPage: CustomWebPage(name: "测试页面", url: "https://www.bilibili.com"),
        isPresented: .constant(true)
    )
    .environmentObject(ThemeManager())
    .environmentObject(UserPreferencesManager())
}
