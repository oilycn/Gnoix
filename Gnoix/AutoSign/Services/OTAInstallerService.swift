import Foundation
import UIKit
import Network
import Security
import Combine
import AVFoundation
import Darwin
import GnoixPluginKit

/// 极速音频后台保活引擎 (Feather / ForgeSign / SideStore 行业成熟方案)
public final class InstallKeepAlive {
    public static let shared = InstallKeepAlive()
    
    private let engine = AVAudioEngine()
    private var samplePhase: Float = 0.0
    private lazy var source = AVAudioSourceNode { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
        guard let self = self else { return noErr }
        let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
        for buffer in buffers {
            guard let ptr = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            for frame in 0..<Int(frameCount) {
                self.samplePhase += 0.01
                if self.samplePhase > 2.0 * Float.pi {
                    self.samplePhase -= 2.0 * Float.pi
                }
                ptr[frame] = sin(self.samplePhase) * 0.0001
            }
        }
        return noErr
    }
    
    private static let audioSessionQueue = DispatchQueue(label: "cn.oily.gnoix.ota.audio", qos: .userInitiated)
    private(set) var isActive = false
    private var watchdog: Task<Void, Never>?
    private var sourceAttached = false
    
    public func start() {
        guard !isActive else { return }
        isActive = true
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleInterruption), name: AVAudioSession.interruptionNotification, object: nil)

        watchdog?.cancel()
        watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10 * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.stop()
        }

        Self.audioSessionQueue.async { [weak self] in
            guard let self, self.isActive else { return }
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true, options: .notifyOthersOnDeactivation)
                if !self.sourceAttached {
                    self.engine.attach(self.source)
                    self.engine.connect(self.source, to: self.engine.mainMixerNode, format: nil)
                    self.sourceAttached = true
                }
                self.engine.mainMixerNode.outputVolume = 0.05
                try self.engine.start()
                NSLog("[InstallKeepAlive] 🔊 突破静音检测的后台音频保活引擎启动成功")
            } catch {
                NSLog("[InstallKeepAlive] ⚠️ 启动保活失败: %@", error.localizedDescription)
                self.isActive = false
            }
        }
    }
    
    @objc private func handleInterruption(notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        if type == .ended {
            if let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt,
               AVAudioSession.InterruptionOptions(rawValue: optionsValue).contains(.shouldResume) {
                Self.audioSessionQueue.async { [weak self] in
                    guard let self, self.isActive else { return }
                    try? AVAudioSession.sharedInstance().setActive(true)
                    try? self.engine.start()
                }
            }
        }
    }
    
    public func stop() {
        guard isActive else { return }
        isActive = false
        watchdog?.cancel()
        watchdog = nil
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.interruptionNotification, object: nil)
        Self.audioSessionQueue.async { [weak self] in
            guard let self else { return }
            self.engine.stop()
            try? AVAudioSession.sharedInstance().setActive(false)
            NSLog("[InstallKeepAlive] ⏹ 后台音频保活已停止")
        }
    }
}

/// 极速本地 HTTPS/HTTP OTA (Over-The-Air) 无线安装服务
public final class OTAInstallerService: ObservableObject {
    public static let shared = OTAInstallerService()
    
    public let httpPort: UInt16 = 28080
    public let httpsPort: UInt16 = 28443
    public let localHttpsPort: UInt16 = 28444
    public let backloopDomain: String = "gnoix.backloop.dev"
    
    public static let defaultManifestServerURL = "https://ipa.gnoix.com/"
    public static let fallbackManifestServerURL = "https://api.palera.in/genPlist"
    
    @Published public private(set) var isServerRunning: Bool = false
    @Published public private(set) var activeHttpPort: UInt16 = 28080
    @Published public var preferLANIP: Bool {
        didSet {
            UserDefaults.standard.set(preferLANIP, forKey: "gnoix_ota_prefer_lan_ip")
        }
    }
    @Published public var isRootCATrusted: Bool {
        didSet {
            UserDefaults.standard.set(isRootCATrusted, forKey: "gnoix_root_ca_trusted")
        }
    }
    @Published public var manifestServerURL: String {
        didSet {
            UserDefaults.standard.set(manifestServerURL, forKey: "gnoix_manifest_server_url")
        }
    }
    
    private var httpListener: NWListener?
    private var httpsListener: NWListener?
    private var localHttpsListener: NWListener?
    private var isBackloopCertTrusted: Bool = false
    private var isLocalCertSystemTrusted: Bool = false
    private var currentPackagePath: String?
    private var currentBundleID: String = ""
    private var currentAppName: String = ""
    private var currentAppVersion: String = "1.0.0"
    private var currentPackageDownloadURL: String = ""
    private var currentBaseHTTPSURL: String = ""
    private var lastGeneratedITMSURL: String = ""
    
    // 修复 1：必须使用 .concurrent 并发队列！否则 appstored 并发拉取 Range 时会互相阻塞死锁！
    private let serverQueue = DispatchQueue(label: "cn.oily.gnoix.ota.server", qos: .userInitiated, attributes: .concurrent)
    private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
    private var keepAliveWorkItem: DispatchWorkItem?
    // 宿主 OTA 覆盖更新：系统 appstored 可能使用多个 Range 请求而非一次性整包请求，
    // 必须按区间去重累计已交付字节，覆盖完整 IPA 后才能安全退出旧进程完成覆盖安装。
    private let deliveryLock = NSLock()
    private var deliveredByteRanges: [(start: Int64, end: Int64)] = []
    private var hostPackageTotalBytes: Int64 = 0
    private var hostExitScheduled = false
    /// 仅当本次 OTA 安装目标确实是当前运行的宿主 App 时才允许自动退出覆盖安装。
    private var currentIsHostPackage = false
    
    private init() {
        self.isRootCATrusted = UserDefaults.standard.bool(forKey: "gnoix_root_ca_trusted")
        self.preferLANIP = UserDefaults.standard.bool(forKey: "gnoix_ota_prefer_lan_ip")
        let savedURL = UserDefaults.standard.string(forKey: "gnoix_manifest_server_url")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let saved = savedURL, !saved.isEmpty {
            self.manifestServerURL = saved
        } else {
            self.manifestServerURL = Self.defaultManifestServerURL
        }
        // 后台静默同步最新 Let's Encrypt 公信回环证书 (对齐 Feather ServerPack 机制)
        Task.detached(priority: .utility) { [weak self] in
            await self?.refreshBackloopCertificateIfNeeded()
        }
    }
    
    /// 测试指定清单服务器是否能正常响应 XML plist
    public func testManifestServer(urlString: String) async -> (success: Bool, latency: Int, message: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty else {
            return (false, 0, "无效的服务器 URL")
        }
        
        guard var components = URLComponents(string: trimmed) else {
            return (false, 0, "无效的服务器 URL")
        }
        if components.path.isEmpty {
            components.path = "/"
        }
        var queryItems = components.queryItems ?? []
        queryItems.append(URLQueryItem(name: "bundleid", value: "cn.oily.Gnoix"))
        queryItems.append(URLQueryItem(name: "name", value: "Gnoix"))
        queryItems.append(URLQueryItem(name: "version", value: "1.0.0"))
        queryItems.append(URLQueryItem(name: "fetchurl", value: "http://127.0.0.1:28080/package.ipa"))
        components.queryItems = queryItems
        guard let reqURL = components.url else {
            return (false, 0, "无法构造测试请求 URL")
        }
        
        let start = Date()
        var req = URLRequest(url: reqURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 8.0)
        req.httpMethod = "GET"
        
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let latency = Int(Date().timeIntervalSince(start) * 1000)
            guard let httpResp = response as? HTTPURLResponse else {
                return (false, latency, "未能获取有效的 HTTP 响应")
            }
            guard (200...299).contains(httpResp.statusCode) else {
                return (false, latency, "HTTP 状态码错误: \(httpResp.statusCode)")
            }
            if let text = String(data: data, encoding: .utf8), text.contains("<plist") {
                return (true, latency, "节点响应极速，XML 清单格式校验通过！")
            } else {
                return (false, latency, "响应成功但未返回合规的 Apple 清单 XML")
            }
        } catch {
            let latency = Int(Date().timeIntervalSince(start) * 1000)
            return (false, latency, "请求超时或网络连接失败: \(error.localizedDescription)")
        }
    }
    
    // MARK: - 后台保活机制
    
    public func beginBackgroundKeepAlive() {
        endBackgroundKeepAlive()
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "OTAInstallServerKeepAlive") { [weak self] in
            self?.endBackgroundKeepAlive()
        }
        
        let workItem = DispatchWorkItem { [weak self] in
            self?.endBackgroundKeepAlive()
        }
        self.keepAliveWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 180, execute: workItem)
    }
    
    public func endBackgroundKeepAlive() {
        keepAliveWorkItem?.cancel()
        keepAliveWorkItem = nil
        if bgTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskId)
            bgTaskId = .invalid
        }
    }
    
    // MARK: - 证书与描述文件加载
    
    /// 后台异步同步 Let's Encrypt *.backloop.dev 公信 SSL 证书 (对齐 Feather ServerPack)
    public func refreshBackloopCertificateIfNeeded() async {
        guard let url = URL(string: "https://backloop.dev/pack.json") else { return }
        do {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8.0)
            req.httpMethod = "GET"
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cert = json["cert"] as? String,
                  let ca = json["ca"] as? String,
                  let k1 = json["key1"] as? String,
                  let k2 = json["key2"] as? String else { return }
            let fullKey = k1 + k2
            if let p12Data = ZSignBridge.createLegacyP12(fromCertPEM: cert, caPEM: ca, keyPEM: fullKey, password: "1") {
                if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                    let cacheURL = docs.appendingPathComponent("backloop_cached.p12")
                    try? p12Data.write(to: cacheURL, options: .atomic)
                    NSLog("[OTAInstaller] 🎉 成功后台同步并缓存 Let's Encrypt *.backloop.dev 公信 SSL 证书 (大小: %d 字节)", p12Data.count)
                }
            }
        } catch {
            NSLog("[OTAInstaller] 后台拉取 backloop.dev 证书未完成: %@", error.localizedDescription)
        }
    }
    
    /// 检测当前网络环境/DNS 下 gnoix.backloop.dev 是否指向 127.0.0.1 (未被 Fake-IP 代理劫持)
    public func isBackloopDNSLoopback() -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        if getaddrinfo(backloopDomain, nil, &hints, &res) == 0, let first = res {
            defer { freeaddrinfo(res) }
            guard let addr = first.pointee.ai_addr else { return false }
            return addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { ptr in
                var ipStr = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &(ptr.pointee.sin_addr), &ipStr, socklen_t(INET_ADDRSTRLEN))
                let ip = String(cString: ipStr)
                return ip == "127.0.0.1"
            }
        }
        return false
    }
    
    private func createTLSOptions(resourceName: String, verifyHost: String? = nil) -> (options: NWProtocolTLS.Options, isSystemTrusted: Bool)? {
        var possibleURLs: [URL] = []
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            possibleURLs.append(docs.appendingPathComponent("\(resourceName)_cached.p12"))
        }
        possibleURLs.append(contentsOf: [
            Bundle.main.url(forResource: resourceName, withExtension: "p12", subdirectory: "Certificates"),
            Bundle.main.url(forResource: resourceName, withExtension: "p12", subdirectory: "AutoSign/Certificates"),
            Bundle.main.url(forResource: resourceName, withExtension: "p12"),
            Bundle.main.bundleURL.appendingPathComponent("Certificates/\(resourceName).p12"),
            Bundle.main.bundleURL.appendingPathComponent("AutoSign/Certificates/\(resourceName).p12"),
            Bundle.main.bundleURL.appendingPathComponent("\(resourceName).p12")
        ].compactMap { $0 })
        
        // 兜底遍历查找 Bundle 内同名 .p12
        if let enumerator = FileManager.default.enumerator(at: Bundle.main.bundleURL, includingPropertiesForKeys: nil) {
            for case let fileURL as URL in enumerator {
                if fileURL.lastPathComponent == "\(resourceName).p12" && !possibleURLs.contains(fileURL) {
                    possibleURLs.append(fileURL)
                }
            }
        }
        
        guard let p12URL = possibleURLs.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let p12Data = try? Data(contentsOf: p12URL) else {
            return nil
        }
        
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: "1"]
        var status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        if status != errSecSuccess {
            // iOS 17+ SecPKCS12Import 对现代加密算法 P12 报 -25293，自动通过 OpenSSL 转换为传统 3DES/SHA1 P12
            if let legacyData = try? ZSignBridge.convertToLegacyP12Data(p12Data, password: "1") {
                status = SecPKCS12Import(legacyData as CFData, options as CFDictionary, &items)
            }
        }
        guard status == errSecSuccess,
              let arr = items as? [[String: Any]],
              let dict = arr.first,
              let rawIdentity = dict[kSecImportItemIdentity as String] else {
            NSLog("[OTAInstaller] ⚠️ 导入 %@.p12 失败 (OSStatus: %d)", resourceName, status)
            return nil
        }
        
        let identity = rawIdentity as! SecIdentity
        let chain = (dict[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
        let secId: sec_identity_t?
        if !chain.isEmpty {
            secId = sec_identity_create_with_certificates(identity, chain as CFArray)
        } else {
            secId = sec_identity_create(identity)
        }
        guard let validSecId = secId else {
            NSLog("[OTAInstaller] ⚠️ 创建 sec_identity 失败")
            return nil
        }
        
        var isSystemTrusted = false
        if let host = verifyHost {
            var certRef: SecCertificate?
            if SecIdentityCopyCertificate(identity, &certRef) == errSecSuccess, let cert = certRef {
                let policy = SecPolicyCreateSSL(true, host as CFString)
                var trustRef: SecTrust?
                var certList = [cert]
                certList.append(contentsOf: chain)
                if SecTrustCreateWithCertificates(certList as CFArray, policy, &trustRef) == errSecSuccess, let trust = trustRef {
                    var error: CFError?
                    isSystemTrusted = SecTrustEvaluateWithError(trust, &error)
                    if isSystemTrusted {
                        NSLog("[OTAInstaller] ✅ 证书 %@ 对主机 %@ 信任评估: 100%% 通过系统受信！", resourceName, host)
                    } else if let err = error {
                        NSLog("[OTAInstaller] 🔍 证书 %@ 对主机 %@ 信任评估: 未通过 (%@)", resourceName, host, (err as Error).localizedDescription)
                    }
                }
            }
        }
        
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, validSecId)
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite_group(tlsOptions.securityProtocolOptions, .default)
        return (tlsOptions, isSystemTrusted)
    }
    
    public func getRootCAMobileConfigURL() -> URL? {
        var possibleURLs = [
            Bundle.main.url(forResource: "GnoixRootCA", withExtension: "mobileconfig", subdirectory: "Certificates"),
            Bundle.main.url(forResource: "GnoixRootCA", withExtension: "mobileconfig", subdirectory: "AutoSign/Certificates"),
            Bundle.main.url(forResource: "GnoixRootCA", withExtension: "mobileconfig"),
            Bundle.main.bundleURL.appendingPathComponent("Certificates/GnoixRootCA.mobileconfig"),
            Bundle.main.bundleURL.appendingPathComponent("AutoSign/Certificates/GnoixRootCA.mobileconfig"),
            Bundle.main.bundleURL.appendingPathComponent("GnoixRootCA.mobileconfig")
        ].compactMap { $0 }
        
        if let enumerator = FileManager.default.enumerator(at: Bundle.main.bundleURL, includingPropertiesForKeys: nil) {
            for case let fileURL as URL in enumerator {
                if fileURL.lastPathComponent == "GnoixRootCA.mobileconfig" && !possibleURLs.contains(fileURL) {
                    possibleURLs.append(fileURL)
                }
            }
        }
        
        for url in possibleURLs where FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        return nil
    }
    
    public func getRootCAMobileConfigData() -> Data? {
        if let url = getRootCAMobileConfigURL(), let data = try? Data(contentsOf: url) {
            return data
        }
        return nil
    }
    
    private func generateIconData(size: CGFloat) -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let img = renderer.image { ctx in
            UIColor(red: 0.15, green: 0.55, blue: 0.95, alpha: 1.0).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        }
        return img.pngData() ?? Data()
    }
    
    // MARK: - 网络接口与主 IP 探测
    
    /// 获取当前物理网络环境的主局域网 IPv4 地址 (通常为 en0 Wi-Fi IP，如 10.10.10.x 或 192.168.x.x)
    public func getPrimaryLANIP() -> String? {
        NetworkInterface.primaryLANIPv4()
    }
    
    /// 获取根据当前网络策略决定的下发主 Host (默认稳定使用 127.0.0.1，保证与 server.p12 证书 Common Name 严格一致)
    public func getPreferredHost() -> String {
        // 仅当用户在设置面板中主动开启了【优先局域网 IP 直连】且探测到有效 Wi-Fi IP 时才使用局域网 IP
        if preferLANIP, let lan = getPrimaryLANIP(), !lan.isEmpty {
            return lan
        }
        return "127.0.0.1"
    }
    
    // MARK: - 服务启动与停止
    
    @discardableResult
    public func ensureServersRunning() -> Bool {
        // 关键防护 1：若 HTTP 监听器已就绪，严禁重复重建，避免引发 Network.NWError 48 (Address already in use)
        if let h = httpListener, h.state == .ready {
            if !self.isServerRunning {
                DispatchQueue.main.async { self.isServerRunning = true }
            }
            return true
        }
        
        stopServers()
        
        // 1. 启动 HTTP 28080 (或 28081) 监听器 (开启 noDelay 禁用 Nagle 算法，毫秒级响应小包探测)
        var startedHttp = false
        for targetPort in [httpPort, httpPort + 1] {
            do {
                let tcpOptions = NWProtocolTCP.Options()
                tcpOptions.noDelay = true
                tcpOptions.enableKeepalive = false
                let tcpParams = NWParameters(tls: nil, tcp: tcpOptions)
                tcpParams.allowLocalEndpointReuse = true
                tcpParams.includePeerToPeer = true
                let hListener = try NWListener(using: tcpParams, on: NWEndpoint.Port(rawValue: targetPort)!)
                hListener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        NSLog("[OTAInstaller] ✅ HTTP %d 监听器就绪", targetPort)
                    case .failed(let err):
                        NSLog("[OTAInstaller] ⚠️ HTTP %d 监听器异常: %@", targetPort, err.localizedDescription)
                    default:
                        break
                    }
                }
                hListener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn, isTLS: false)
                }
                hListener.start(queue: serverQueue)
                self.httpListener = hListener
                self.activeHttpPort = targetPort
                startedHttp = true
                break
            } catch {
                NSLog("[OTAInstaller] ⚠️ 启动 HTTP %d 失败，尝试下一端口: %@", targetPort, error.localizedDescription)
            }
        }
        
        guard startedHttp else {
            NSLog("[OTAInstaller] ❌ HTTP 本地直装服务完全启动失败")
            return false
        }
        
        // 2. 启动主要 HTTPS 28443 监听器 (仅当 Let's Encrypt 公信证书通过系统受信时才启用直装，若被吊销则静默跳过)
        if let (tlsOptions, isTrusted) = createTLSOptions(resourceName: "backloop", verifyHost: backloopDomain) {
            self.isBackloopCertTrusted = isTrusted
            do {
                let tcpOptions = NWProtocolTCP.Options()
                tcpOptions.noDelay = true
                let httpsParams = NWParameters(tls: tlsOptions, tcp: tcpOptions)
                httpsParams.allowLocalEndpointReuse = true
                httpsParams.includePeerToPeer = true
                let sListener = try NWListener(using: httpsParams, on: NWEndpoint.Port(rawValue: httpsPort)!)
                sListener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        NSLog("[OTAInstaller] ✅ HTTPS %d 安全直装监听器就绪 (系统受信=%d)", self?.httpsPort ?? 28443, isTrusted ? 1 : 0)
                    case .failed(let err):
                        NSLog("[OTAInstaller] ⚠️ HTTPS %d 监听器异常: %@", self?.httpsPort ?? 28443, err.localizedDescription)
                    default:
                        break
                    }
                }
                sListener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn, isTLS: true)
                }
                sListener.start(queue: serverQueue)
                self.httpsListener = sListener
            } catch {
                NSLog("[OTAInstaller] ⚠️ 启动 HTTPS 28443 监听失败: %@", error.localizedDescription)
            }
        } else {
            self.isBackloopCertTrusted = false
        }
        
        // 3. 启动次级本地 HTTPS 28444 监听器 (绑定本地 server.p12，评估系统是否真正信任自签根证书)
        if let (localTLSOptions, isTrusted) = createTLSOptions(resourceName: "server", verifyHost: "127.0.0.1") {
            self.isLocalCertSystemTrusted = isTrusted
            do {
                let tcpOptions = NWProtocolTCP.Options()
                tcpOptions.noDelay = true
                let localHttpsParams = NWParameters(tls: localTLSOptions, tcp: tcpOptions)
                localHttpsParams.allowLocalEndpointReuse = true
                localHttpsParams.includePeerToPeer = true
                let lListener = try NWListener(using: localHttpsParams, on: NWEndpoint.Port(rawValue: localHttpsPort)!)
                lListener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        NSLog("[OTAInstaller] ✅ 本地 IP 备用 HTTPS %d 监听器就绪 (系统受信=%d)", self?.localHttpsPort ?? 28444, isTrusted ? 1 : 0)
                    case .failed(let err):
                        NSLog("[OTAInstaller] ⚠️ 本地 IP 备用 HTTPS %d 监听器异常: %@", self?.localHttpsPort ?? 28444, err.localizedDescription)
                    default:
                        break
                    }
                }
                lListener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn, isTLS: true)
                }
                lListener.start(queue: serverQueue)
                self.localHttpsListener = lListener
            } catch {
                NSLog("[OTAInstaller] ⚠️ 启动本地 HTTPS 28444 失败: %@", error.localizedDescription)
            }
        } else {
            self.isLocalCertSystemTrusted = false
        }
        
        DispatchQueue.main.async {
            self.isServerRunning = true
        }
        NSLog("[OTAInstaller] 🎉 本地 OTA 服务就绪完成: HTTP:%d, 主HTTPS:%@ (受信=%d), 本地HTTPS:%@ (受信=%d)",
              activeHttpPort,
              self.httpsListener != nil ? "\(httpsPort)" : "未启动",
              isBackloopCertTrusted ? 1 : 0,
              self.localHttpsListener != nil ? "\(localHttpsPort)" : "未启动",
              isLocalCertSystemTrusted ? 1 : 0)
        return true
    }
    
    public func stopServers() {
        httpListener?.cancel()
        httpListener = nil
        httpsListener?.cancel()
        httpsListener = nil
        localHttpsListener?.cancel()
        localHttpsListener = nil
        DispatchQueue.main.async {
            self.isServerRunning = false
        }
    }
    
    // MARK: - 请求分发与连接处理 (独立短连接 + 标准 TCP FIN 优雅关闭架构)
    
    private func handleConnection(_ connection: NWConnection, isTLS: Bool) {
        connection.start(queue: serverQueue)
        readRequest(from: connection, isTLS: isTLS)
    }
    
    private func readRequest(from connection: NWConnection, isTLS: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty, let reqString = String(data: data, encoding: .utf8) {
                self.processHTTPRequest(reqString, connection: connection, isTLS: isTLS)
            } else if isComplete || error != nil {
                connection.cancel()
            }
        }
    }
    
    /// 优雅关闭连接：发送 TCP FIN 后等待对端 (appstored) 读完缓冲区并主动断开，避免 cancel() 产生 TCP RST 导致卡在“正在加载/等待中”
    private func closeConnection(_ connection: NWConnection) {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.serverQueue.asyncAfter(deadline: .now() + 10.0) {
                connection.cancel()
            }
        })
    }
    
    private func processHTTPRequest(_ reqString: String, connection: NWConnection, isTLS: Bool) {
        guard let firstLine = reqString.components(separatedBy: "\r\n").first else {
            connection.cancel()
            return
        }
        
        let tokens = firstLine.components(separatedBy: " ")
        guard tokens.count >= 2 else {
            connection.cancel()
            return
        }
        
        let method = tokens[0].uppercased()
        let path = tokens[1]
        let isHead = (method == "HEAD")
        
        NSLog("[OTAInstaller] 收到请求 (%@): %@ %@", isTLS ? "HTTPS" : "HTTP", method, path)
        DispatchQueue.main.async {
            AutoSignManager.shared.logSigning("📥 [OTA直装] 收到 \(method) \(path)")
        }
        
        if path == "/install" || path == "/install.html" {
            let html = generateInstallHTML()
            let htmlData = html.data(using: .utf8) ?? Data()
            let headers = [
                "Content-Type: text/html; charset=utf-8",
                "Content-Length: \(htmlData.count)",
                "Cache-Control: no-store, no-cache",
                "Connection: close"
            ]
            sendHTTPData(connection, status: "200 OK", headers: headers, body: isHead ? nil : htmlData)
            return
        }
        
        if path.contains("/ca.mobileconfig") {
            guard let profileData = getRootCAMobileConfigData() else {
                sendHTTPResponse(connection, status: "404 Not Found", contentType: "text/plain", body: "Config Profile Not Found".data(using: .utf8)!)
                return
            }
            let headers = [
                "Content-Type: application/x-apple-aspen-config",
                "Content-Disposition: attachment; filename=\"GnoixRootCA.mobileconfig\"",
                "Content-Length: \(profileData.count)",
                "Connection: close"
            ]
            sendHTTPData(connection, status: "200 OK", headers: headers, body: isHead ? nil : profileData)
            
        } else if path.contains("/manifest.plist") {
            let xmlString = generateManifestXML()
            guard let xmlData = xmlString.data(using: .utf8) else {
                connection.cancel()
                return
            }
            let headers = [
                "Content-Type: application/x-plist; charset=utf-8",
                "Content-Length: \(xmlData.count)",
                "Access-Control-Allow-Origin: *",
                "Cache-Control: no-store, no-cache",
                "Connection: close"
            ]
            sendHTTPData(connection, status: "200 OK", headers: headers, body: isHead ? nil : xmlData)
            
        } else if path.contains("/app57x57.png") {
            let iconData = generateIconData(size: 57)
            let headers = [
                "Content-Type: image/png",
                "Content-Length: \(iconData.count)",
                "Connection: close"
            ]
            sendHTTPData(connection, status: "200 OK", headers: headers, body: isHead ? nil : iconData)
            
        } else if path.contains("/app512x512.png") {
            let iconData = generateIconData(size: 512)
            let headers = [
                "Content-Type: image/png",
                "Content-Length: \(iconData.count)",
                "Connection: close"
            ]
            sendHTTPData(connection, status: "200 OK", headers: headers, body: isHead ? nil : iconData)
            
        } else if (path.contains("/package") && path.contains(".ipa")) || path.hasSuffix(".ipa") {
            guard let ipaPath = currentPackagePath,
                  FileManager.default.fileExists(atPath: ipaPath),
                  let fileHandle = FileHandle(forReadingAtPath: ipaPath) else {
                sendHTTPResponse(connection, status: "404 Not Found", contentType: "text/plain", body: "Package Not Found".data(using: .utf8)!)
                return
            }
            
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: ipaPath)[.size] as? Int64) ?? 0
            
            var rangeStart: Int64 = 0
            var rangeEnd: Int64 = fileSize - 1
            var isRangeRequest = false
            
            if let rangeLine = reqString.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("range:") }) {
                NSLog("[OTAInstaller] 🔍 客户端 Range 请求: %@", rangeLine)
                if let parsed = parseRangeHeader(rangeLine, fileSize: fileSize) {
                    rangeStart = parsed.start
                    rangeEnd = parsed.end
                    isRangeRequest = true
                } else {
                    let headers = [
                        "Content-Type: text/plain",
                        "Content-Range: bytes */\(fileSize)",
                        "Connection: close"
                    ]
                    sendHTTPData(connection, status: "416 Range Not Satisfiable", headers: headers, body: isHead ? nil : "Range Not Satisfiable".data(using: .utf8)!)
                    try? fileHandle.close()
                    return
                }
            }
            
            let contentLength = max(0, rangeEnd - rangeStart + 1)
            let status = isRangeRequest ? "206 Partial Content" : "200 OK"
            
            var headers = [
                "Content-Type: application/octet-stream",
                "Accept-Ranges: bytes",
                "Content-Length: \(contentLength)",
                "Cache-Control: no-store, no-cache",
                "Connection: close"
            ]
            if isRangeRequest {
                headers.append("Content-Range: bytes \(rangeStart)-\(rangeEnd)/\(fileSize)")
            }
            
            var headerString = "HTTP/1.1 \(status)\r\n"
            for h in headers {
                headerString += "\(h)\r\n"
            }
            headerString += "\r\n"
            
            guard let headerData = headerString.data(using: .utf8) else {
                try? fileHandle.close()
                connection.cancel()
                return
            }
            
            if isHead {
                try? fileHandle.close()
                NSLog("[OTAInstaller] ⚡️ [HEAD] 发送探活响应头 (%lld bytes)", contentLength)
                connection.send(content: headerData, completion: .contentProcessed { [weak self] _ in
                    self?.closeConnection(connection)
                })
            } else {
                NSLog("[OTAInstaller] 🚀 正在向系统下发 IPA 数据流 (Range: %lld-%lld, Content-Length: %lld)...", rangeStart, rangeEnd, contentLength)
                connection.send(content: headerData, completion: .contentProcessed { [weak self] error in
                    if error == nil {
                        let isFull = (contentLength >= fileSize)
                        self?.streamFileChunks(from: UInt64(rangeStart), length: contentLength, fileHandle: fileHandle, connection: connection, isFullFile: isFull)
                    } else {
                        try? fileHandle.close()
                        connection.cancel()
                    }
                })
            }
        } else {
            sendHTTPResponse(connection, status: "200 OK", contentType: "text/plain", body: "Gnoix OTA Server Active".data(using: .utf8)!)
        }
    }
    
    // MARK: - RFC 7233 HTTP Range 严密解析器
    
    private func parseRangeHeader(_ rangeHeader: String, fileSize: Int64) -> (start: Int64, end: Int64)? {
        guard fileSize > 0, let eqIndex = rangeHeader.firstIndex(of: "=") else { return nil }
        let rawSpec = rangeHeader[rangeHeader.index(after: eqIndex)...].trimmingCharacters(in: .whitespaces)
        let spec = rawSpec.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? rawSpec
        
        let components = spec.components(separatedBy: "-")
        guard components.count == 2 else { return nil }
        
        let firstStr = components[0].trimmingCharacters(in: .whitespaces)
        let secondStr = components[1].trimmingCharacters(in: .whitespaces)
        
        if firstStr.isEmpty {
            if let suffixLen = Int64(secondStr), suffixLen > 0 {
                let start = max(0, fileSize - suffixLen)
                let end = fileSize - 1
                return (start, end)
            }
            return nil
        } else if secondStr.isEmpty {
            if let start = Int64(firstStr), start >= 0, start < fileSize {
                return (start, fileSize - 1)
            }
            return nil
        } else {
            if let start = Int64(firstStr), let end = Int64(secondStr), start >= 0, start <= end, start < fileSize {
                let validEnd = min(end, fileSize - 1)
                return (start, validEnd)
            }
            return nil
        }
    }
    
    // MARK: - 文件分块流式传输

    private static func isCurrentHostBundleID(_ bundleID: String) -> Bool {
        let hostID = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
        return bundleID.caseInsensitiveCompare(hostID) == .orderedSame
    }

    private func finishPackageDelivery(rangeStart: Int64, length: Int64, isFullFile: Bool, connection: NWConnection) {
        // 严格精确匹配当前运行的宿主 Bundle ID，避免按名称包含 gnoix 或前缀误判非宿主应用并退出宿主。
        let isHost = self.currentIsHostPackage
        if !isHost {
            if isFullFile {
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                    InstallKeepAlive.shared.stop()
                    self?.endBackgroundKeepAlive()
                }
            }
            self.closeConnection(connection)
            return
        }

        guard length > 0 else {
            self.closeConnection(connection)
            return
        }
        let end = rangeStart + length - 1
        var shouldExit = false
        deliveryLock.lock()
        deliveredByteRanges.append((start: rangeStart, end: end))
        let sorted = deliveredByteRanges.sorted { $0.start < $1.start }
        var cursor: Int64 = 0
        for interval in sorted {
            if interval.start > cursor { break }
            if interval.end >= cursor {
                cursor = interval.end + 1
            }
        }
        if hostPackageTotalBytes > 0 && cursor >= hostPackageTotalBytes && !hostExitScheduled {
            hostExitScheduled = true
            shouldExit = true
        }
        deliveryLock.unlock()
        self.closeConnection(connection)

        guard shouldExit else { return }
        DispatchQueue.main.async {
            AutoSignManager.shared.logSigning("✅ [OTA直装] 宿主 IPA 全部字节已完整交付给系统（含 Range 分片），1.5 秒后自动退出以完成覆盖更新...")
        }
        NSLog("[OTAInstaller] 🛑 宿主 IPA 全部字节已交付完成 (total=%lld)，延迟 1.5 秒执行 exit(0) 交由系统完成覆盖安装...", hostPackageTotalBytes)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            NSLog("[OTAInstaller] 🛑 宿主更新包已完整交付，执行 exit(0) 交由系统完成桌面覆盖更新")
            exit(0)
        }
    }

    private func streamFileChunks(from offset: UInt64, length: Int64, fileHandle: FileHandle, connection: NWConnection, isFullFile: Bool) {
        var remaining = length
        let chunkSize = 256 * 1024
        try? fileHandle.seek(toOffset: offset)
        
        func sendNext() {
            guard remaining > 0 else {
                try? fileHandle.close()
                self.finishPackageDelivery(rangeStart: Int64(offset), length: length, isFullFile: isFullFile, connection: connection)
                return
            }
            
            let toRead = min(Int(remaining), chunkSize)
            let chunk = fileHandle.readData(ofLength: toRead)
            if chunk.isEmpty {
                try? fileHandle.close()
                self.closeConnection(connection)
                return
            }
            
            remaining -= Int64(chunk.count)
            
            connection.send(
                content: chunk,
                contentContext: .defaultMessage,
                isComplete: false,
                completion: .contentProcessed { [weak self] error in
                    guard let self = self else { return }
                    if error == nil {
                        sendNext()
                    } else {
                        try? fileHandle.close()
                        connection.cancel()
                    }
                }
            )
        }
        
        sendNext()
    }
    
    private func sendHTTPResponse(_ connection: NWConnection, status: String, contentType: String, body: Data) {
        let headers = [
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Connection: close"
        ]
        sendHTTPData(connection, status: status, headers: headers, body: body)
    }
    
    private func sendHTTPData(_ connection: NWConnection, status: String, headers: [String], body: Data?) {
        var headerString = "HTTP/1.1 \(status)\r\n"
        for h in headers {
            headerString += "\(h)\r\n"
        }
        headerString += "\r\n"
        
        var fullData = headerString.data(using: .utf8) ?? Data()
        if let body = body {
            fullData.append(body)
        }
        
        connection.send(content: fullData, completion: .contentProcessed { [weak self] _ in
            self?.closeConnection(connection)
        })
    }
    
    // MARK: - 清单与安装引导页面生成
    
    /// 生成 Safari 一键安装本地 HTML 页面 (极简 Apple 原生质感卡片)
    private func generateInstallHTML() -> String {
        let safeTitle = currentAppName.isEmpty ? "已签名应用" : currentAppName
        let safeBundleID = currentBundleID.isEmpty ? "cn.oily.App" : currentBundleID
        let itms = lastGeneratedITMSURL
        let host = getPreferredHost()
        let port = activeHttpPort
        let iconURL = "http://\(host):\(port)/app512x512.png"
        
        return """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no, viewport-fit=cover">
            <title>安装 \(safeTitle)</title>
            <style>
                * { -webkit-tap-highlight-color: transparent; }
                body {
                    margin: 0; padding: 24px;
                    background-color: #F2F2F7;
                    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", Arial, sans-serif;
                    display: flex; flex-direction: column; align-items: center; justify-content: center;
                    min-height: 85vh; color: #1C1C1E;
                }
                .card {
                    background: #FFFFFF; border-radius: 24px; padding: 36px 24px 28px;
                    width: 100%; max-width: 330px; box-sizing: border-box;
                    box-shadow: 0 10px 30px rgba(0,0,0,0.06); text-align: center;
                }
                .app-icon {
                    width: 88px; height: 88px; border-radius: 20px;
                    box-shadow: 0 6px 16px rgba(0,0,0,0.12); margin-bottom: 18px; object-fit: cover;
                }
                .app-name { font-size: 21px; font-weight: 700; margin: 0 0 6px; }
                .app-meta { font-size: 13px; color: #8E8E93; margin: 0 0 26px; font-family: ui-monospace, Menlo, monospace; word-break: break-all; }
                .install-btn {
                    display: block; width: 100%; background: #007AFF; color: #FFFFFF;
                    text-decoration: none; padding: 14px 0; border-radius: 14px;
                    font-size: 16px; font-weight: 600; box-shadow: 0 4px 14px rgba(0,122,255,0.35);
                    transition: all 0.15s ease;
                }
                .install-btn:active { transform: scale(0.97); opacity: 0.9; }
                .tips { font-size: 12px; color: #8E8E93; margin-top: 20px; line-height: 1.5; text-align: left; background: #F8F9FA; padding: 12px 14px; border-radius: 12px; }
                .tips b { color: #3A3A3C; }
            </style>
        </head>
        <body>
            <div class="card">
                <img class="app-icon" src="\(iconURL)" alt="Icon">
                <h1 class="app-name">\(safeTitle)</h1>
                <p class="app-meta">v\(currentAppVersion) • \(safeBundleID)</p>
                <a class="install-btn" href="\(itms)">立即安装至桌面</a>
                <div class="tips">
                    <b>💡 安装提示：</b><br>
                    1. 点击上方按钮，在弹出的提示中点击【打开】，并确认【安装】；<br>
                    2. Gnoix 正在后台持续稳定下发安装包，请退回主屏幕观察桌面图标转圈完成覆盖；<br>
                    3. 覆盖完成后，直接点击桌面全新 Gnoix 图标启动即可生效！
                </div>
            </div>
        </body>
        </html>
        """
    }
    
    private func generateManifestXML() -> String {
        let safeTitle = currentAppName
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
        let safeBundleID = currentBundleID
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            
        let base = currentBaseHTTPSURL.isEmpty ? "https://\(backloopDomain):\(httpsPort)" : currentBaseHTTPSURL
        let pkgURL = currentPackageDownloadURL.isEmpty ? "\(base)/package.ipa" : currentPackageDownloadURL
            
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0">
        <dict>
            <key>items</key>
            <array>
                <dict>
                    <key>assets</key>
                    <array>
                        <dict>
                            <key>kind</key>
                            <string>software-package</string>
                            <key>url</key>
                            <string>\(pkgURL)</string>
                        </dict>
                        <dict>
                            <key>kind</key>
                            <string>display-image</string>
                            <key>url</key>
                            <string>\(base)/app57x57.png</string>
                        </dict>
                        <dict>
                            <key>kind</key>
                            <string>full-size-image</string>
                            <key>url</key>
                            <string>\(base)/app512x512.png</string>
                        </dict>
                    </array>
                    <key>metadata</key>
                    <dict>
                        <key>bundle-identifier</key>
                        <string>\(safeBundleID)</string>
                        <key>bundle-version</key>
                        <string>\(currentAppVersion)</string>
                        <key>kind</key>
                        <string>software</string>
                        <key>title</key>
                        <string>\(safeTitle)</string>
                    </dict>
                </dict>
            </array>
        </dict>
        </plist>
        """
    }
    
    // MARK: - 用户操作接口
    
    public func getSafariInstallPageURL() -> URL? {
        let host = getPreferredHost()
        return URL(string: "http://\(host):\(activeHttpPort)/install")
    }
    
    @MainActor
    public func openSafariInstallPage() {
        _ = ensureServersRunning()
        beginBackgroundKeepAlive()
        if let url = getSafariInstallPageURL() {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }
    
    @MainActor
    public func downloadRootCAProfile() {
        _ = ensureServersRunning()
        beginBackgroundKeepAlive()
        
        let host = getPreferredHost()
        guard let url = URL(string: "http://\(host):\(activeHttpPort)/ca.mobileconfig") else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
    
    @MainActor
    public func openCertificateTrustSettings() {
        if let url = URL(string: "App-Prefs:root=General&path=About/CERT_TRUST_SETTINGS"), UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url)
        } else if let url = URL(string: "App-Prefs:root=General&path=ManagedConfigurationList"), UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url)
        } else if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
    
    @MainActor
    public func triggerLocalOTAInstall(
        ipaURL: URL,
        bundleID: String,
        appName: String,
        appVersion: String? = nil
    ) -> (success: Bool, message: String) {
        guard FileManager.default.fileExists(atPath: ipaURL.path) else {
            return (false, "待安装的 IPA 产物不存在")
        }
        
        self.currentPackagePath = ipaURL.path
        self.currentBundleID = bundleID
        self.currentAppName = appName
        self.currentIsHostPackage = Self.isCurrentHostBundleID(bundleID)
        self.currentAppVersion = appVersion ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        deliveryLock.lock()
        deliveredByteRanges.removeAll()
        hostPackageTotalBytes = (try? FileManager.default.attributesOfItem(atPath: ipaURL.path)[.size] as? Int64) ?? 0
        hostExitScheduled = false
        deliveryLock.unlock()
        
        guard ensureServersRunning() else {
            return (false, "本地 OTA 传输服务启动失败")
        }
        
        // 开启后台双重保活
        InstallKeepAlive.shared.start()
        beginBackgroundKeepAlive()
        
        let ts = Int(Date().timeIntervalSince1970)
        let isLoopbackValid = isBackloopDNSLoopback()
        let hasBackloopHTTPS = (httpsListener != nil && isBackloopCertTrusted)
        
        var itmsURLString: String = ""
        var isFullyLocal = false
        var channelDesc = ""
        let host = getPreferredHost()
        
        if isLoopbackValid && hasBackloopHTTPS {
            // 🌟 黄金通道：Let's Encrypt 公信 *.backloop.dev 回环全本地极速安装 (Feather 标杆方案，0 Root CA 配置)
            isFullyLocal = true
            let base = "https://\(backloopDomain):\(httpsPort)"
            self.currentBaseHTTPSURL = base
            let pkgURL = "\(base)/package_\(ts).ipa"
            self.currentPackageDownloadURL = pkgURL
            let localManifestURL = "\(base)/manifest.plist?t=\(ts)"
            
            let encodedManifest = localManifestURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? localManifestURL
            itmsURLString = "itms-services://?action=download-manifest&url=\(encodedManifest)"
            channelDesc = "公信回环全本地安全通道 (HTTPS:\(httpsPort), 免安装根证书)"
            NSLog("[OTAInstaller] 🌟 采用公信回环直接直装: %@", itmsURLString)
        } else {
            // 🚀 核心修复：
            // 1. 本地证书 server.p12 绑定的 Common Name 严格是 127.0.0.1！
            //    只有当 Host 为 127.0.0.1 且系统受信根证书时，才走本地 HTTPS (28444)；
            // 2. 若 Host 为局域网 IP 或未配置根证书信任，必须强制走纯净免证书的 HTTP (端口 \(activeHttpPort))，
            //    严禁将局域网 IP 拼入 HTTPS，防止 iOS 抛出 Hostname Mismatch 导致握手被系统直接掐断！
            let isHost127 = (host == "127.0.0.1")
            let canUseLocalHTTPS = isHost127 && (isLocalCertSystemTrusted || isRootCATrusted) && localHttpsListener != nil
            let scheme = canUseLocalHTTPS ? "https" : "http"
            let port = canUseLocalHTTPS ? localHttpsPort : activeHttpPort
            let pkgURL = "\(scheme)://\(host):\(port)/package_\(ts).ipa"
            self.currentPackageDownloadURL = pkgURL
            self.currentBaseHTTPSURL = "\(scheme)://\(host):\(port)"
            channelDesc = "本地直装通道 (\(scheme.uppercased()):\(port), Host:\(host))"
            
            let rawBase = manifestServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let activeBase = rawBase.isEmpty ? Self.defaultManifestServerURL : rawBase
            
            guard var components = URLComponents(string: activeBase) else {
                return (false, "无效的清单服务器地址: \(activeBase)")
            }
            if components.path.isEmpty {
                components.path = "/"
            }
            var queryItems = components.queryItems ?? []
            queryItems.append(URLQueryItem(name: "bundleid", value: bundleID))
            queryItems.append(URLQueryItem(name: "name", value: appName))
            queryItems.append(URLQueryItem(name: "version", value: currentAppVersion))
            queryItems.append(URLQueryItem(name: "fetchurl", value: pkgURL))
            components.queryItems = queryItems
            
            guard let manifestURL = components.url else {
                return (false, "无法组装清单请求 URL")
            }
            
            let remoteManifestAPI = manifestURL.absoluteString
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            let encodedManifest = remoteManifestAPI.addingPercentEncoding(withAllowedCharacters: allowed) ?? remoteManifestAPI
            itmsURLString = "itms-services://?action=download-manifest&url=\(encodedManifest)"
        }
        
        self.lastGeneratedITMSURL = itmsURLString
        
        NSLog("[OTAInstaller] 📦 本地下发 IPA 源: %@, 协议: %@", currentPackageDownloadURL, channelDesc)
        DispatchQueue.main.async {
            AutoSignManager.shared.logSigning("🌐 [OTA直装] 通道就绪: \(channelDesc)")
        }
        
        guard let itmsURL = URL(string: itmsURLString) else {
            return (false, "生成安装协议链接失败")
        }
        
        NSLog("[OTAInstaller] 🚀 正在唤起系统 OTA 协议: %@", itmsURLString)
        let isHostOverwrite = bundleID.caseInsensitiveCompare(Bundle.main.bundleIdentifier ?? "") == .orderedSame
        if isHostOverwrite && (BuiltInLoopbackVPNManager.shared.isEnabled || GnoixProxyVPNRegistry.shared.isEnabled) {
            Task { @MainActor in
                _ = await BuiltInLoopbackVPNManager.shared.stopAndWaitUntilDisconnected()
                _ = await GnoixProxyVPNRegistry.shared.stopAndWaitUntilDisconnected()
                UIApplication.shared.open(itmsURL, options: [:]) { success in
                    NSLog("[OTAInstaller] itms-services 打开回调(已自动断开内置 VPN): %d", success)
                }
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                UIApplication.shared.open(itmsURL, options: [:]) { success in
                    NSLog("[OTAInstaller] itms-services 打开回调: %d", success)
                }
            }
        }
        
        var tip = "已发送安装请求！系统正在弹出“是否安装《\(appName)》”，点击【安装】即可在桌面自动完成安装！"
        if !isFullyLocal {
            tip += "\n\n💡 若桌面图标一直显示“等待中”，可在控制台中点击【Safari 引导安装】或尝试暂时关闭代理软件重试！"
        }
        return (true, tip)
    }
}
