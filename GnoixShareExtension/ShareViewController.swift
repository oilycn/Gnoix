import UIKit
import UniformTypeIdentifiers

/// Gnoix 系统分享扩展：在 Safari / 微信 / 任意外部 App 的系统分享菜单中显示「Gnoix」，
/// 提取网页链接或自定义 URL Scheme，自动编码为 gnoix://open-url?url=<base64url> 唤醒宿主并路由至目标容器应用。
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private var didHandleShare = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didHandleShare else { return }
        didHandleShare = true
        extractSharedURL { [weak self] sharedURLString in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let raw = sharedURLString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                    self.finishExtension()
                    return
                }
                self.handoffToGnoixHost(targetURLString: raw)
            }
        }
    }

    private func extractSharedURL(completion: @escaping (String?) -> Void) {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            completion(nil)
            return
        }

        let providers = items.flatMap { $0.attachments ?? [] }
        let urlType = UTType.url.identifier
        let textType = UTType.plainText.identifier

        // 1. 优先读取标准 URL 附件 (Safari / 微信网页分享 / Chrome 等)
        if let urlProvider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(urlType) }) {
            urlProvider.loadItem(forTypeIdentifier: urlType, options: nil) { item, _ in
                if let url = item as? URL {
                    completion(url.absoluteString)
                } else if let str = item as? String, !str.isEmpty {
                    completion(str)
                } else if let data = item as? Data, let str = String(data: data, encoding: .utf8), !str.isEmpty {
                    completion(str)
                } else {
                    completion(nil)
                }
            }
            return
        }

        // 2. 降级读取纯文本附件，自动提取其中的链接 (支持微信/微博/小红书等带文案的分享)
        if let textProvider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(textType) }) {
            textProvider.loadItem(forTypeIdentifier: textType, options: nil) { [weak self] item, _ in
                let text: String?
                if let str = item as? String {
                    text = str
                } else if let data = item as? Data {
                    text = String(data: data, encoding: .utf8)
                } else {
                    text = nil
                }
                completion(self?.extractFirstURL(from: text ?? ""))
            }
            return
        }

        completion(nil)
    }

    private func extractFirstURL(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 若文本本身就是一个自定义 Scheme URL (如 bilibili:// 或 wxwork://)
        if let direct = URL(string: trimmed), let scheme = direct.scheme, !scheme.isEmpty, trimmed.contains("://") {
            return trimmed
        }

        // 用 NSDataDetector 从带文案的分享文本中提取首个 http/https 链接
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = detector.firstMatch(in: trimmed, options: [], range: range),
               let url = match.url {
                return url.absoluteString
            }
        }
        return nil
    }

    private func handoffToGnoixHost(targetURLString: String) {
        let base64URL = Data(targetURLString.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        guard let launchURL = URL(string: "gnoix://open-url?url=\(base64URL)") else {
            finishExtension()
            return
        }

        // 在后台队列通过 LSApplicationWorkspace 唤醒宿主并携带 PayloadURL（对齐 LiveContainer 官方 iOS 18~27 方案），
        // 等待调度回调后再结束扩展，避免扩展提前退出导致跳转被系统丢弃。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.openHostURLViaWorkspace(launchURL) {
                DispatchQueue.main.async {
                    self?.finishExtension()
                }
            }
        }
    }

    /// 对齐 LiveContainer ShareExtension 官方方案：使用 LSApplicationWorkspace + _LSOpenConfiguration 携带 PayloadURL 直接唤醒宿主
    private func openHostURLViaWorkspace(_ url: URL, completion: @escaping () -> Void) {
        guard let workspaceCls = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
              let workspace = workspaceCls.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject else {
            DispatchQueue.main.async {
                self.openHostURLFallback(url)
                completion()
            }
            return
        }

        let extBundleID = Bundle.main.bundleIdentifier ?? ""
        let hostBundleID = (extBundleID as NSString).deletingPathExtension

        let payloadKey: String = {
            if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "FBSOpenApplicationOptionKeyPayloadURL") {
                let ptr = sym.assumingMemoryBound(to: NSString.self)
                return ptr.pointee as String
            }
            return "__PayloadURL"
        }()

        let openCfgSel = NSSelectorFromString("openApplicationWithBundleIdentifier:usingConfiguration:completionHandler:")
        if !hostBundleID.isEmpty,
           let configCls = NSClassFromString("_LSOpenConfiguration") as? NSObject.Type,
           workspace.responds(to: openCfgSel) {
            let config = configCls.init()
            config.setValue([payloadKey: url as NSURL], forKey: "frontBoardOptions")

            let sema = DispatchSemaphore(value: 0)
            var didSucceed = false

            typealias OpenWithConfigIMP = @convention(c) (
                AnyObject,
                Selector,
                NSString,
                AnyObject,
                @escaping @convention(block) (ObjCBool, NSError?) -> Void
            ) -> Void

            if let method = class_getInstanceMethod(type(of: workspace), openCfgSel) {
                let imp = unsafeBitCast(method_getImplementation(method), to: OpenWithConfigIMP.self)
                imp(workspace, openCfgSel, hostBundleID as NSString, config) { ok, _ in
                    didSucceed = ok.boolValue
                    sema.signal()
                }
                _ = sema.wait(timeout: .now() + 2.5)
            }

            if didSucceed {
                completion()
                return
            }
        }

        // 兜底 1：workspace openURL:
        let wsOpenURLSel = NSSelectorFromString("openURL:")
        if workspace.responds(to: wsOpenURLSel) {
            _ = workspace.perform(wsOpenURLSel, with: url as NSURL)
            usleep(200_000)
            completion()
            return
        }

        // 兜底 2：Responder 链 / extensionContext
        DispatchQueue.main.async {
            self.openHostURLFallback(url)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                completion()
            }
        }
    }

    private func openHostURLFallback(_ url: URL) {
        let openWithOptionsSel = NSSelectorFromString("openURL:options:completionHandler:")
        let legacyOpenSel = NSSelectorFromString("openURL:")

        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: openWithOptionsSel) {
                typealias OpenWithOptionsIMP = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                if let method = class_getInstanceMethod(type(of: current), openWithOptionsSel) {
                    let imp = unsafeBitCast(method_getImplementation(method), to: OpenWithOptionsIMP.self)
                    imp(current, openWithOptionsSel, url as NSURL, [:], nil)
                    return
                }
            }
            if current.responds(to: legacyOpenSel) {
                _ = current.perform(legacyOpenSel, with: url)
                return
            }
            responder = current.next
        }

        extensionContext?.open(url, completionHandler: nil)
    }

    private func finishExtension() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
