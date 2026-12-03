import SwiftUI
import GnoixPluginKit
import WebKit
import Combine

// MARK: - WebPlayer Navigation Controller
final class WebPlayerNavigationController: ObservableObject {
    public weak var webView: WKWebView?
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var isLoading: Bool = false
    @Published var errorMessage: String? = nil

    func goBack() {
        webView?.goBack()
    }

    func goForward() {
        webView?.goForward()
    }

    func reload() {
        webView?.reload()
    }
}

// MARK: - Enhanced WebPlayerView
// 优化特性：
// 1. 加载状态显示与导航控制
// 2. 错误处理和恢复
// 3. 网络状态监听
// 4. URL 验证与导航栏/底栏通透适配

struct WebPlayerView: UIViewRepresentable {
    let url: String
    var isFullscreen: Bool = false
    var controller: WebPlayerNavigationController? = nil
    
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        
        // 针对防采集密码保护的 Cookie (如 ddys pageLogin=ok) 仅针对相关域名按需注入
        if url.contains("ddys") {
            let scriptSource = "try { document.cookie = 'pageLogin=ok; path=/; domain=' + window.location.hostname; } catch(e) {}"
            let userScript = WKUserScript(source: scriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: false)
            configuration.userContentController.addUserScript(userScript)
        }
        
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = true
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        webView.scrollView.contentInsetAdjustmentBehavior = isFullscreen ? .never : .automatic
        context.coordinator.setWebView(webView)
        
        if let validURL = context.coordinator.validateURL(url) {
            if validURL.host?.contains("ddys") == true, let host = validURL.host {
                let cookieProps: [HTTPCookiePropertyKey: Any] = [
                    .name: "pageLogin",
                    .value: "ok",
                    .domain: host,
                    .path: "/"
                ]
                if let cookie = HTTPCookie(properties: cookieProps) {
                    webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
                }
            }
            var request = URLRequest(url: validURL)
            if validURL.host?.contains("ddys") == true {
                request.setValue("pageLogin=ok", forHTTPHeaderField: "Cookie")
            }
            context.coordinator.lastRequestedURLString = url
            webView.load(request)
        }
        
        return webView
    }
    
    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.attachController(controller, to: uiView)

        let desiredBehavior: UIScrollView.ContentInsetAdjustmentBehavior = isFullscreen ? .never : .automatic
        if uiView.scrollView.contentInsetAdjustmentBehavior != desiredBehavior {
            uiView.scrollView.contentInsetAdjustmentBehavior = desiredBehavior
            uiView.scrollView.setNeedsLayout()
        }

        if context.coordinator.lastRequestedURLString != url,
           let validURL = context.coordinator.validateURL(url) {
            context.coordinator.lastRequestedURLString = url
            var request = URLRequest(url: validURL)
            request.setValue("pageLogin=ok", forHTTPHeaderField: "Cookie")
            uiView.load(request)
        }
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }
    
    class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: WebPlayerView
        var lastRequestedURLString: String?
        @Published var isLoading = false
        @Published var errorMessage: String?
        @Published var canRetry = false
        
        private var networkObserver: NSObjectProtocol?
        private var retryTimer: Timer?
        private weak var webView: WKWebView?
        private var observations: [NSKeyValueObservation] = []
        
        init(parent: WebPlayerView) {
            self.parent = parent
            super.init()
            setupNetworkObserver()
        }
        
        deinit {
            observations.removeAll()
            removeNetworkObserver()
            stopRetryTimer()
        }
        
        // MARK: - URL Validation
        func validateURL(_ urlString: String) -> URL? {
            guard !urlString.isEmpty else { return nil }
            
            var cleanURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            
            if !cleanURL.hasPrefix("http://") && !cleanURL.hasPrefix("https://") && !cleanURL.hasPrefix("file://") {
                cleanURL = "https://" + cleanURL
            }
            
            if let url = URL(string: cleanURL) {
                return url
            }
            if let encoded = cleanURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               let url = URL(string: encoded) {
                return url
            }
            return nil
        }
        
        // MARK: - WebView Access
        func setWebView(_ webView: WKWebView) {
            self.webView = webView
            attachController(parent.controller, to: webView)
            setupWebViewObservers(webView)
        }

        func attachController(_ controller: WebPlayerNavigationController?, to webView: WKWebView) {
            guard let controller = controller else { return }
            controller.webView = webView
            if controller.canGoBack != webView.canGoBack {
                controller.canGoBack = webView.canGoBack
            }
            if controller.canGoForward != webView.canGoForward {
                controller.canGoForward = webView.canGoForward
            }
            if controller.isLoading != webView.isLoading {
                controller.isLoading = webView.isLoading
            }
        }

        private func setupWebViewObservers(_ webView: WKWebView) {
            observations.removeAll()
            observations.append(webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                guard let self = self, let ctrl = self.parent.controller else { return }
                DispatchQueue.main.async {
                    if ctrl.canGoBack != view.canGoBack {
                        ctrl.canGoBack = view.canGoBack
                    }
                }
            })
            observations.append(webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                guard let self = self, let ctrl = self.parent.controller else { return }
                DispatchQueue.main.async {
                    if ctrl.canGoForward != view.canGoForward {
                        ctrl.canGoForward = view.canGoForward
                    }
                }
            })
            observations.append(webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                guard let self = self, let ctrl = self.parent.controller else { return }
                DispatchQueue.main.async {
                    if ctrl.isLoading != view.isLoading {
                        ctrl.isLoading = view.isLoading
                    }
                }
            })
        }
        
        // MARK: - Network Observer
        private func setupNetworkObserver() {
            networkObserver = NotificationCenter.default.addObserver(
                forName: .networkReconnected,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleNetworkReconnect()
            }
            
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleNetworkDisconnected),
                name: .networkDisconnected,
                object: nil
            )
        }
        
        private func removeNetworkObserver() {
            if let observer = networkObserver {
                NotificationCenter.default.removeObserver(observer)
            }
            NotificationCenter.default.removeObserver(self, name: .networkDisconnected, object: nil)
        }
        
        @objc private func handleNetworkDisconnected() {
            canRetry = true
        }
        
        private func handleNetworkReconnect() {
            if canRetry {
                reloadCurrentURL()
                canRetry = false
            }
        }
        
        // MARK: - Retry Logic
        private func retryLoading() {
            stopRetryTimer()
            
            retryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
                self?.reloadCurrentURL()
            }
        }
        
        private func stopRetryTimer() {
            retryTimer?.invalidate()
            retryTimer = nil
        }
        
        private func reloadCurrentURL() {
            guard let webView = webView, let validURL = validateURL(parent.url) else {
                return
            }
            
            isLoading = true
            errorMessage = nil
            
            let request = URLRequest(url: validURL)
            webView.load(request)
        }
        
        // MARK: - WKNavigationDelegate
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            isLoading = true
            errorMessage = nil
            DispatchQueue.main.async { [weak self] in
                if self?.parent.controller?.errorMessage != nil {
                    self?.parent.controller?.errorMessage = nil
                }
            }
        }
        
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            isLoading = false
        }
        
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading = false
            errorMessage = nil
            DispatchQueue.main.async { [weak self] in
                if self?.parent.controller?.errorMessage != nil {
                    self?.parent.controller?.errorMessage = nil
                }
            }
        }
        
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            isLoading = false
            
            let nsError = error as NSError
            
            switch nsError.code {
            case NSURLErrorCancelled:
                errorMessage = nil
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                errorMessage = "网络连接失败，请检查网络设置"
                canRetry = true
            case NSURLErrorTimedOut:
                errorMessage = "请求超时，正在重试..."
                canRetry = true
                retryLoading()
            default:
                errorMessage = "加载失败: \(error.localizedDescription)"
                canRetry = true
            }
            let msg = errorMessage
            DispatchQueue.main.async { [weak self] in
                self?.parent.controller?.errorMessage = msg
            }
        }
        
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            isLoading = false
            
            let nsError = error as NSError
            
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                errorMessage = "网络连接失败，请检查网络设置"
                canRetry = true
            case NSURLErrorTimedOut:
                errorMessage = "请求超时，正在重试..."
                canRetry = true
                retryLoading()
            default:
                errorMessage = "加载失败: \(error.localizedDescription)"
                canRetry = true
            }
            let msg = errorMessage
            DispatchQueue.main.async { [weak self] in
                self?.parent.controller?.errorMessage = msg
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            if webView.url != nil {
                webView.reload()
            } else {
                reloadCurrentURL()
            }
        }
        
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url {
                let scheme = url.scheme?.lowercased()
                if scheme != "http" && scheme != "https" && scheme != "about" && scheme != "blob" && scheme != "data" && scheme != "file" {
                    // 支持三方 App URL Scheme 唤醒 (如 bilibili://, alipays://, weixin://)
                    if UIApplication.shared.canOpenURL(url) {
                        UIApplication.shared.open(url, options: [:], completionHandler: nil)
                    }
                    decisionHandler(.cancel)
                    return
                }
            }
            decisionHandler(.allow)
        }
        
        func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
               let serverTrust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        }
        
        // MARK: - WKUIDelegate (支持弹窗新标签在当前页打开，彻底解决 target="_blank" 点击无效白屏)
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }
        
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler() })
            if let topVC = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.windows.first(where: { $0.isKeyWindow })?.rootViewController {
                topVC.present(alert, animated: true)
            } else {
                completionHandler()
            }
        }
        
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
            if let topVC = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.windows.first(where: { $0.isKeyWindow })?.rootViewController {
                topVC.present(alert, animated: true)
            } else {
                completionHandler(false)
            }
        }
    }
}
