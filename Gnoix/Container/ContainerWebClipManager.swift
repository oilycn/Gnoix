//
//  ContainerWebClipManager.swift
//  Gnoix
//
//  创建与分发沙盒容器桌面快速开启配置描述文件 (WebClip MobileConfig)
//  支持在 iOS 桌面生成与容器应用完全一致的独立应用图标，点击直接唤醒沙盒运行
//

import UIKit
import SwiftUI
import Darwin

// MARK: - 1. 极轻量本地一次性 HTTP 服务 (用于 Safari 协议下载安装描述文件)

public final class LocalProfileServer {
    public static let shared = LocalProfileServer()
    private var serverSocket: Int32 = -1
    private var isServing = false
    private let queue = DispatchQueue(label: "cn.oily.Gnoix.LocalProfileServer", qos: .userInitiated)
    
    private init() {}
    
    /// 在 127.0.0.1 随机端口启动极速微型服务
    public func serve(data: Data, filename: String, completion: @escaping (URL?) -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.stop()
            
            let sock = socket(AF_INET, SOCK_STREAM, 0)
            guard sock >= 0 else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            
            var yes: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(0).bigEndian // 0 让操作系统分配可用随机端口
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            
            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0 else {
                Darwin.close(sock)
                DispatchQueue.main.async { completion(nil) }
                return
            }
            
            var assignedAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &assignedAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(sock, $0, &addrLen)
                }
            }
            let port = UInt16(bigEndian: assignedAddr.sin_port)
            
            guard Darwin.listen(sock, 5) == 0 else {
                Darwin.close(sock)
                DispatchQueue.main.async { completion(nil) }
                return
            }
            
            self.serverSocket = sock
            self.isServing = true
            
            let safeName = filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "webclip.mobileconfig"
            let downloadURL = URL(string: "http://127.0.0.1:\(port)/\(safeName)")
            
            DispatchQueue.main.async {
                completion(downloadURL)
            }
            
            self.acceptLoop(serverSock: sock, profileData: data, filename: filename)
        }
    }
    
    private func acceptLoop(serverSock: Int32, profileData: Data, filename: String) {
        var servedCount = 0
        let maxRequests = 3
        
        while isServing && servedCount < maxRequests {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientSock = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(serverSock, $0, &clientLen)
                }
            }
            guard clientSock >= 0 else { break }
            servedCount += 1
            
            // 读取少量请求头以保持 HTTP 握手完整
            var buffer = [UInt8](repeating: 0, count: 2048)
            _ = Darwin.recv(clientSock, &buffer, buffer.count, 0)
            
            // 构造标准 Apple Configuration Profile HTTP 响应
            let encodedFilename = filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "webclip.mobileconfig"
            let header = "HTTP/1.1 200 OK\r\n" +
                         "Content-Type: application/x-apple-aspen-config\r\n" +
                         "Content-Disposition: attachment; filename=\"\(encodedFilename)\"\r\n" +
                         "Content-Length: \(profileData.count)\r\n" +
                         "Connection: close\r\n\r\n"
            
            if let headerData = header.data(using: .utf8) {
                _ = headerData.withUnsafeBytes { Darwin.send(clientSock, $0.baseAddress, headerData.count, 0) }
            }
            _ = profileData.withUnsafeBytes { Darwin.send(clientSock, $0.baseAddress, profileData.count, 0) }
            Darwin.close(clientSock)
        }
        
        // 10 秒后自动优雅关闭，释放端口
        DispatchQueue.global().asyncAfter(deadline: .now() + 10.0) { [weak self] in
            self?.stop()
        }
    }
    
    public func stop() {
        isServing = false
        if serverSocket >= 0 {
            Darwin.close(serverSocket)
            serverSocket = -1
        }
    }
}

// MARK: - 2. WebClip 描述文件生成与管理引擎

public final class ContainerWebClipManager {
    public static let shared = ContainerWebClipManager()
    
    private init() {}
    
    /// 生成符合 Apple 规范的容器应用图标高画质 PNG 数据
    public static func generateIconData(for app: ContainerAppItem) -> Data {
        let targetSize = CGSize(width: 180, height: 180)
        
        if let original = app.iconImage {
            let renderer = UIGraphicsImageRenderer(size: targetSize)
            let rendered = renderer.image { _ in
                original.draw(in: CGRect(origin: .zero, size: targetSize))
            }
            if let png = rendered.pngData() {
                return png
            }
        }
        
        // 兜底：若未提取到图标，生成高质量拟物渐变 + 首字符图标
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let fallback = renderer.image { context in
            let rect = CGRect(origin: .zero, size: targetSize)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 40)
            path.addClip()
            
            let colors = [
                UIColor(red: 0.15, green: 0.45, blue: 0.95, alpha: 1.0).cgColor,
                UIColor(red: 0.08, green: 0.22, blue: 0.65, alpha: 1.0).cgColor
            ] as CFArray
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: targetSize.width, y: targetSize.height), options: [])
            }
            
            let initial = String(app.name.prefix(1))
            let font = UIFont.systemFont(ofSize: 80, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.white
            ]
            let str = NSAttributedString(string: initial, attributes: attrs)
            let strSize = str.size()
            let origin = CGPoint(x: (targetSize.width - strSize.width) / 2.0, y: (targetSize.height - strSize.height) / 2.0)
            str.draw(at: origin)
        }
        return fallback.pngData() ?? Data()
    }
    
    /// 构建完整的 .mobileconfig XML 描述文件数据
    public static func generateWebClipMobileConfig(for app: ContainerAppItem) -> Data? {
        let iconData = generateIconData(for: app)
        let clipUUID = UUID().uuidString
        let profileUUID = UUID().uuidString
        
        // Gnoix 独家沙盒快速开启协议，杜绝与系统安装的原版 LiveContainer 产生 URL 抢占与冲突
        var urlComp = URLComponents()
        urlComp.scheme = "gnoix"
        urlComp.host = "livecontainer-launch"
        urlComp.queryItems = [
            URLQueryItem(name: "folder-name", value: app.folderName),
            URLQueryItem(name: "bundle-name", value: app.folderName),
            URLQueryItem(name: "container-folder-name", value: app.dataUUID),
            URLQueryItem(name: "bundle-id", value: app.bundleId)
        ]
        let launchURL = urlComp.url?.absoluteString ?? "gnoix://launch-container?folder-name=\(app.folderName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? app.folderName)"
        let hostBundleID = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        
        let webClipDict: [String: Any] = [
            "FullScreen": true,
            "Icon": iconData,
            "IgnoreManifestScope": true,
            "IsRemovable": true,
            "Label": app.name,
            "PayloadDescription": "Web Clip for launching \(app.name) in Gnoix Container",
            "PayloadDisplayName": app.name,
            "PayloadIdentifier": "cn.oily.Gnoix.webclip.\(app.folderName).\(clipUUID)",
            "PayloadType": "com.apple.webClip.managed",
            "PayloadUUID": clipUUID,
            "PayloadVersion": 1,
            "Precomposed": true, // 保持原图质感，禁用系统额外高光
            "URL": launchURL,
            "TargetApplicationBundleIdentifier": hostBundleID
        ]
        
        let profileDict: [String: Any] = [
            "ConsentText": [
                "default": "此描述文件将在主屏幕生成《\(app.name)》快捷图标，点击可直接进入沙盒容器运行应用。"
            ],
            "PayloadContent": [webClipDict],
            "PayloadDescription": "在主屏幕创建《\(app.name)》沙盒快速开启图标",
            "PayloadDisplayName": "\(app.name) - 快捷开启",
            "PayloadIdentifier": "cn.oily.Gnoix.profile.webclip.\(app.folderName)",
            "PayloadOrganization": "Gnoix",
            "PayloadRemovalDisallowed": false,
            "PayloadType": "Configuration",
            "PayloadUUID": profileUUID,
            "PayloadVersion": 1
        ]
        
        return try? PropertyListSerialization.data(fromPropertyList: profileDict, format: .xml, options: 0)
    }
    
    /// 将描述文件保存至临时目录，供原生分享菜单 (UIActivityViewController) 调用
    public static func writeTempMobileConfig(for app: ContainerAppItem) -> URL? {
        guard let data = generateWebClipMobileConfig(for: app) else { return nil }
        let cleanName = app.name.components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        let filename = (cleanName.isEmpty ? "App" : cleanName) + "_快捷开启.mobileconfig"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        do {
            try data.write(to: tempURL, options: .atomic)
            return tempURL
        } catch {
            return nil
        }
    }
    
    /// 启动本地临时微型服务并通过 Safari 唤起描述文件下载
    public static func installWebClipViaSafari(for app: ContainerAppItem, completion: @escaping (Bool) -> Void) {
        guard let data = generateWebClipMobileConfig(for: app) else {
            completion(false)
            return
        }
        let cleanName = app.name.components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        let filename = (cleanName.isEmpty ? "App" : cleanName) + ".mobileconfig"
        
        LocalProfileServer.shared.serve(data: data, filename: filename) { downloadURL in
            guard let url = downloadURL else {
                completion(false)
                return
            }
            UIApplication.shared.open(url, options: [:]) { success in
                completion(success)
            }
        }
    }
    
    /// 尝试直接跳转系统“描述文件与设备管理”页面
    public static func openSystemSettingsForProfile() {
        let prefs = [
            "App-prefs:General&path=ManagedConfigurationList",
            "App-prefs:General&path=PROFILE",
            "App-prefs:root=General",
            UIApplication.openSettingsURLString
        ]
        for pref in prefs {
            if let url = URL(string: pref), UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                return
            }
        }
    }
}

// MARK: - 3. 创建快捷开启弹窗页面 (SwiftUI Sheet)

public struct ContainerWebClipSheetView: View {
    public let app: ContainerAppItem
    @Environment(\.presentationMode) var presentationMode
    
    @State private var isDownloading: Bool = false
    @State private var showShareSheet: Bool = false
    @State private var tempShareURL: URL? = nil
    @State private var alertMessage: String = ""
    @State private var showAlert: Bool = false
    
    public init(app: ContainerAppItem) {
        self.app = app
    }
    
    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    // MARK: - 1. 顶部预览卡片
                    previewCard
                    
                    // MARK: - 2. 核心安装操作按钮
                    actionButtonsCard
                    
                    // MARK: - 3. 三步安装详细指引
                    tutorialCard
                    
                    // MARK: - 4. 辅助跳转入口
                    settingsJumpButton
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 20)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("创建桌面快捷开启")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        presentationMode.wrappedValue.dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .sheet(isPresented: $showShareSheet) {
                if let url = tempShareURL {
                    ContainerShareSheet(activityItems: [url])
                }
            }
            .alert("提示", isPresented: $showAlert) {
                Button("确定", role: .cancel) {}
            } message: {
                Text(alertMessage)
            }
        }
    }
    
    // MARK: - 预览卡片
    private var previewCard: some View {
        VStack(spacing: 12) {
            if let icon = app.iconImage {
                Image(uiImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 72, height: 72)
                    .cornerRadius(16)
                    .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 16)
                        .fill(LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 72, height: 72)
                        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 4)
                    Text(String(app.name.prefix(1)))
                        .font(.system(size: 32, weight: .bold))
                        .foregroundColor(.white)
                }
            }
            
            Text(app.name)
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(.primary)
            
            Text("通过官方标准 WebClip 配置描述文件\n在主屏幕生成应用图标，点击直接打开沙盒")
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .padding(.horizontal, 16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    // MARK: - 操作按钮卡片
    private var actionButtonsCard: some View {
        VStack(spacing: 12) {
            // 主操作：通过 Safari 快速安装
            Button {
                isDownloading = true
                ContainerWebClipManager.installWebClipViaSafari(for: app) { success in
                    isDownloading = false
                    if !success {
                        alertMessage = "启动描述文件下载服务失败，请尝试使用“分享或存储描述文件”方式安装。"
                        showAlert = true
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if isDownloading {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "arrow.down.app.fill")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    Text(isDownloading ? "正在下载描述文件..." : "一键添加到主屏幕 (推荐)")
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Color.blue)
                .cornerRadius(12)
            }
            
            // 次要操作：保存/分享 .mobileconfig
            Button {
                if let url = ContainerWebClipManager.writeTempMobileConfig(for: app) {
                    tempShareURL = url
                    showShareSheet = true
                } else {
                    alertMessage = "生成描述文件数据失败，请检查沙盒存储空间。"
                    showAlert = true
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 14, weight: .medium))
                    Text("分享或存储描述文件到“文件”")
                        .font(.system(size: 14, weight: .medium))
                }
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background(Color(UIColor.tertiarySystemFill))
                .cornerRadius(10)
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    // MARK: - 安装指引
    private var tutorialCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("安装步骤指引")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.primary)
            
            stepRow(step: "1", title: "点击【一键添加到主屏幕】", desc: "Safari 会弹出提示“此网站正在尝试下载配置描述文件”，点击【允许】。")
            stepRow(step: "2", title: "进入系统【设置】", desc: "打开 iPhone / iPad【设置】，顶部会显示【已下载描述文件】。")
            stepRow(step: "3", title: "点击右上角【安装】", desc: "根据系统提示输入解锁密码完成安装，即可在主屏幕看到独立应用图标！")
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    private func stepRow(step: String, title: String, desc: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(step)
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 22, height: 22)
                .background(Color.blue)
                .clipShape(Circle())
                .padding(.top, 1)
            
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.primary)
                Text(desc)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    
    // MARK: - 跳转设置按钮
    private var settingsJumpButton: some View {
        Button {
            ContainerWebClipManager.openSystemSettingsForProfile()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "gearshape")
                    .font(.system(size: 13))
                Text("已下载？点击直接打开系统“设置”查看描述文件")
                    .font(.system(size: 13))
            }
            .foregroundColor(.secondary)
            .padding(.vertical, 8)
        }
    }
}

// MARK: - 4. 原生 UIActivityViewController 桥接

public struct ContainerShareSheet: UIViewControllerRepresentable {
    public let activityItems: [Any]
    public var applicationActivities: [UIActivity]? = nil

    public func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: applicationActivities)
        if let popover = controller.popoverPresentationController {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let window = scenes.first(where: { $0.activationState == .foregroundActive })?.windows.first(where: { $0.isKeyWindow })
                ?? scenes.first?.windows.first
            if let window = window {
                popover.sourceView = window.rootViewController?.view ?? window
                popover.sourceRect = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
        }
        return controller
    }

    public func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
