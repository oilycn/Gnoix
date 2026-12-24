import Foundation
import GnoixPluginKit
import UIKit
import Darwin
import AVFoundation
import UserNotifications

/// 端内免电脑自建配对凭证服务 (iOS 17+ RemotePairing 原生引擎)
/// 基于纯 MIT 开源 IDevice.framework 的 pairable_host_prepare / pairable_host_accept_fd 实现本地配对
@MainActor
public final class OnDevicePairingService: NSObject, ObservableObject, NetServiceDelegate {
    public static let shared = OnDevicePairingService()
    
    public enum PairingStep: Equatable {
        case idle
        case starting
        case broadcasting(port: UInt16)
        case pinGenerated(pin: String)
        case verifying
        case success(udid: String)
        case failure(String)
        
        public static func == (lhs: PairingStep, rhs: PairingStep) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.starting, .starting), (.verifying, .verifying):
                return true
            case (.broadcasting(let p1), .broadcasting(let p2)):
                return p1 == p2
            case (.pinGenerated(let s1), .pinGenerated(let s2)):
                return s1 == s2
            case (.success(let u1), .success(let u2)):
                return u1 == u2
            case (.failure(let e1), .failure(let e2)):
                return e1 == e2
            default:
                return false
            }
        }
    }
    
    @Published public private(set) var currentStep: PairingStep = .idle
    @Published public private(set) var generatedPIN: String? = nil
    @Published public private(set) var statusMessage: String = "未开始"
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var errorMessage: String? = nil
    
    // 环境状态感知
    @Published public private(set) var isVPNActive: Bool = false
    @Published public private(set) var isOnWiFi: Bool = true
    
    private var netService: NetService?
    private var currentOutPath: String?
    private var currentSessionId: UUID?
    private var activePort: UInt16?
    private var activeListenFd: Int32 = -1
    private var activeServiceName: String?
    private var activeTxtDict: [String: Data] = [:]
    private var watchdogTimer: Timer?
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    private var silentAudioPlayer: AVAudioPlayer?
    
    private override init() {
        super.init()
        refreshEnvironment()
    }
    
    /// 刷新当前网络与 VPN 环境状态
    public func refreshEnvironment() {
        self.isVPNActive = LoopbackVPNManager.shared.isConnected || LoopbackVPNManager.shared.getActiveUtunInfo().active
        self.isOnWiFi = NetworkMonitor.shared.isOnWiFi
    }
    
    // MARK: - 启动端内配对
    
    public func startPairing() {
        // 如果正在运行，先干净利落地终止上一个 session
        if isRunning {
            stopPairing()
        }
        
        guard let prepareFn = SideFFI.pairableHostPrepare,
              let acceptFdFn = SideFFI.pairableHostAcceptFd,
              let writePairingFn = SideFFI.rpPairingFileWrite else {
            self.errorMessage = "当前底层通信模块 (IDevice.framework) 未提供 RemotePairing Host 支持"
            self.currentStep = .failure(self.errorMessage!)
            return
        }
        
        refreshEnvironment()
        
        // 预先申请系统通知权限，确保在后台切到「系统设置」时能即时向顶部弹出 PIN 码横幅
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error = error {
                NSLog("[OnDevicePairing] ⚠️ 预申请通知权限异常: %@", error.localizedDescription)
            }
        }
        
        // 启动后台多重保活：原生后台任务 + 静音音频伴音，彻底根除切到系统设置时应用被系统冻结挂起
        startBackgroundKeepAlive()
        
        let sessionId = UUID()
        self.currentSessionId = sessionId
        self.activePort = nil
        self.activeListenFd = -1
        self.isRunning = true
        self.generatedPIN = nil
        self.errorMessage = nil
        self.currentStep = .starting
        self.statusMessage = "正在初始化端内配对服务..."
        
        // 启动 12 秒看门狗守护，防止底层出现未知卡死
        startWatchdog(for: sessionId)
        
        // 确保临时配对文件存储目录
        let tempDir = NSTemporaryDirectory()
        let outPath = (tempDir as NSString).appendingPathComponent("gnoix_remote_pairing_\(sessionId.uuidString).plist")
        self.currentOutPath = outPath
        
        NSLog("[OnDevicePairing] 🚀 启动纯开源 IDevice 自建配对 Session=%@，目标路径: %@", sessionId.uuidString, outPath)
        
        let hostName = "Gnoix"
        let hostModel = "Mac14,2"
        
        // 使用独立的 Context 封装 Session 信息
        let context = PairingSessionContext(sessionId: sessionId, service: self, outPath: outPath)
        let rawContextValue = UInt(bitPattern: Unmanaged.passRetained(context).toOpaque())
        
        // 使用并发后台队列派发，绝不使用串行队列阻塞
        DispatchQueue.global(qos: .userInitiated).async {
            guard let contextPtr = UnsafeMutableRawPointer(bitPattern: rawContextValue) else { return }

            func describeAndFreeError(_ errPtr: UnsafeMutablePointer<IdeviceFfiError>?) -> String {
                guard let errPtr else { return "未知底层错误" }
                let msg = errPtr.pointee.message.map { String(cString: $0) } ?? "错误码 \(errPtr.pointee.code)"
                SideFFI.ideviceErrorFree?(errPtr)
                return msg
            }

            func finishWithError(_ message: String) {
                DispatchQueue.main.async {
                    let retainedCtx = Unmanaged<PairingSessionContext>.fromOpaque(contextPtr).takeRetainedValue()
                    guard let self = retainedCtx.service, self.currentSessionId == sessionId else { return }
                    self.stopWatchdog()
                    self.stopBonjour()
                    self.stopBackgroundKeepAlive()
                    self.isRunning = false
                    self.currentSessionId = nil
                    self.activeListenFd = -1
                    self.activePort = nil
                    self.errorMessage = message
                    self.currentStep = .failure(message)
                    self.statusMessage = "配对失败: \(message)"
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            }

            // 1. 生成 RemotePairing Host 身份与 TXT 广播记录
            var hostHandle: OpaquePointer?
            var serviceIdPtr: UnsafeMutablePointer<CChar>?
            var txtDataPtr: UnsafeMutablePointer<UInt8>?
            var txtLen: UInt = 0
            var hostAltIRK = [UInt8](repeating: 0, count: 16)

            let prepErr = hostName.withCString { cName in
                hostModel.withCString { cModel in
                    hostAltIRK.withUnsafeMutableBufferPointer { irkBuf in
                        prepareFn(
                            cName,
                            cModel,
                            false,
                            &hostHandle,
                            &serviceIdPtr,
                            &txtDataPtr,
                            &txtLen,
                            irkBuf.baseAddress
                        )
                    }
                }
            }
            if let prepErr {
                finishWithError("初始化配对宿主失败: \(describeAndFreeError(prepErr))")
                return
            }
            guard let validHostHandle = hostHandle else {
                finishWithError("初始化配对宿主失败: 句柄为空")
                return
            }
            defer { SideFFI.pairableHostFree?(validHostHandle) }

            let serviceIdStr = serviceIdPtr.map { String(cString: $0) } ?? "Gnoix"
            if let serviceIdPtr { SideFFI.ideviceStringFree?(serviceIdPtr) }

            var txtDict: [String: Data] = [:]
            if let txtDataPtr, txtLen > 0 {
                let plistData = Data(bytes: txtDataPtr, count: Int(txtLen))
                SideFFI.ideviceDataFree?(txtDataPtr, txtLen)
                if let parsed = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] {
                    for (k, v) in parsed {
                        if let d = v as? Data {
                            txtDict[k] = d
                        } else if let s = v as? String, let d = s.data(using: .utf8) {
                            txtDict[k] = d
                        } else if let n = v as? NSNumber, let d = n.stringValue.data(using: .utf8) {
                            txtDict[k] = d
                        }
                    }
                }
            }

            // 2. 创建本地 TCP 监听套接字 (0.0.0.0:0 由系统自动分配可用端口)
            let listenFd = socket(AF_INET, SOCK_STREAM, 0)
            guard listenFd >= 0 else {
                finishWithError("创建本地监听 Socket 失败 (errno=\(errno))")
                return
            }
            var reuse: Int32 = 1
            setsockopt(listenFd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

            var bindAddr = sockaddr_in()
            bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            bindAddr.sin_family = sa_family_t(AF_INET)
            bindAddr.sin_port = 0
            bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

            let bindRes = withUnsafePointer(to: &bindAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(listenFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0, Darwin.listen(listenFd, 4) == 0 else {
                let errCode = errno
                close(listenFd)
                finishWithError("绑定本地配对监听端口失败 (errno=\(errCode))")
                return
            }

            var assignedAddr = sockaddr_in()
            var assignedLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &assignedAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(listenFd, $0, &assignedLen)
                }
            }
            let assignedPort = UInt16(bigEndian: assignedAddr.sin_port)

            DispatchQueue.main.async {
                let sess = Unmanaged<PairingSessionContext>.fromOpaque(contextPtr).takeUnretainedValue()
                sess.service?.activeListenFd = listenFd
                sess.service?.handleReady(sessionId: sess.sessionId, serviceName: serviceIdStr, port: assignedPort, txtDict: txtDict)
            }

            // 3. 阻塞等待系统「开发者模式」发起配对连接
            var peerAddr = sockaddr_storage()
            var peerLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFd = withUnsafeMutablePointer(to: &peerAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFd, $0, &peerLen)
                }
            }
            close(listenFd)

            guard clientFd >= 0 else {
                finishWithError("配对监听已中断")
                return
            }
            defer { close(clientFd) }

            // 4. 在已连接的 TCP Socket 上执行开源 RemotePairing Pair-Setup 握手
            let pinCb: IDevicePairableHostPinCb = { pinPtr, ctx in
                guard let ctx = ctx, let pinPtr = pinPtr else { return }
                let pin = String(cString: pinPtr)
                let sess = Unmanaged<PairingSessionContext>.fromOpaque(ctx).takeUnretainedValue()
                DispatchQueue.main.async {
                    sess.service?.handlePin(sessionId: sess.sessionId, pin: pin)
                }
            }

            var peerDevicePtr: UnsafeMutablePointer<RpPairingPeerDeviceC>?
            var pairingFilePtr: OpaquePointer?
            let acceptErr = acceptFdFn(
                validHostHandle,
                clientFd,
                pinCb,
                contextPtr,
                &peerDevicePtr,
                &pairingFilePtr
            )
            defer {
                if let peerDevicePtr { SideFFI.rpPairingPeerDeviceFree?(peerDevicePtr) }
                if let pairingFilePtr { SideFFI.rpPairingFileFree?(pairingFilePtr) }
            }

            if let acceptErr {
                let errMsg = describeAndFreeError(acceptErr)
                NSLog("[OnDevicePairing] 🏁 pairable_host_accept_fd 返回错误: %@ (Session: %@)", errMsg, sessionId.uuidString)
                finishWithError(errMsg)
                return
            }

            guard let validPairingFile = pairingFilePtr else {
                finishWithError("配对握手完成但未生成配对文件句柄")
                return
            }

            let writeErr = outPath.withCString { cOutPath in
                writePairingFn(validPairingFile, cOutPath)
            }
            if let writeErr {
                finishWithError("保存配对文件失败: \(describeAndFreeError(writeErr))")
                return
            }

            let udidStr = peerDevicePtr?.pointee.udid.map { String(cString: $0) }
            let devName = peerDevicePtr?.pointee.name.map { String(cString: $0) }

            DispatchQueue.main.async {
                let retainedCtx = Unmanaged<PairingSessionContext>.fromOpaque(contextPtr).takeRetainedValue()
                guard let self = retainedCtx.service, self.currentSessionId == sessionId else {
                    NSLog("[OnDevicePairing] ⚠️ Session=%@ 已作废或被用户取消，忽略本次成功回调", sessionId.uuidString)
                    return
                }
                self.stopWatchdog()
                self.stopBonjour()
                self.stopBackgroundKeepAlive()
                self.isRunning = false
                self.currentSessionId = nil
                self.activeListenFd = -1
                self.activePort = nil
                self.handleSuccess(udid: udidStr, deviceName: devName, filePath: outPath)
            }
        }
    }
    
    // MARK: - 停止配对与打断阻塞
    
    public func stopPairing() {
        guard isRunning || currentSessionId != nil else { return }
        NSLog("[OnDevicePairing] 🛑 用户主动取消配对或重置服务")
        
        stopWatchdog()
        stopBonjour()
        stopBackgroundKeepAlive()
        
        if activeListenFd >= 0 {
            Darwin.shutdown(activeListenFd, SHUT_RDWR)
            Darwin.close(activeListenFd)
            activeListenFd = -1
        }
        // 若底层已分配监听端口，主动发送 TCP 虚拟连接唤醒并打断底层 accept() 阻塞
        if let port = self.activePort {
            Self.interruptSocketAt(port: port)
            self.activePort = nil
        }
        
        self.isRunning = false
        self.currentSessionId = nil
        self.currentStep = .idle
        self.statusMessage = "已取消配对"
        self.generatedPIN = nil
        self.errorMessage = nil
        
        if let path = currentOutPath {
            try? FileManager.default.removeItem(atPath: path)
            self.currentOutPath = nil
        }
    }
    
    /// 主动向本地指定端口发送短连接以唤醒打断阻塞的 Socket 监听线程
    private static func interruptSocketAt(port: UInt16) {
        DispatchQueue.global(qos: .background).async {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
            
            let sock = socket(AF_INET, SOCK_STREAM, 0)
            guard sock >= 0 else { return }
            
            var tv = timeval(tv_sec: 0, tv_usec: 300_000) // 300ms 快速超时
            setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            close(sock)
            NSLog("[OnDevicePairing] ⚡️ 已向本地端口 %d 发送主动唤醒信号以释放后台阻塞线程", port)
        }
    }
    
    // MARK: - 看门狗守护
    
    private func startWatchdog(for sessionId: UUID) {
        stopWatchdog()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 12.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.currentSessionId == sessionId, self.currentStep == .starting else { return }
                NSLog("[OnDevicePairing] ⚠️ 启动底层配对服务超时 (12s 未就绪)，触发超时自愈重置")
                self.stopPairing()
                self.errorMessage = "启动本地配对服务超时，请重试"
                self.currentStep = .failure(self.errorMessage!)
                self.statusMessage = self.errorMessage!
            }
        }
    }
    
    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }
    
    // MARK: - 回调处理
    
    fileprivate func handleReady(sessionId: UUID, serviceName: String, port: UInt16, txtDict: [String: Data]) {
        guard self.currentSessionId == sessionId, self.isRunning else { return }
        stopWatchdog()
        self.activePort = port
        self.activeServiceName = serviceName
        self.activeTxtDict = txtDict
        NSLog("[OnDevicePairing] 📡 收到底层就绪通知 (Session: %@)，正在发布 Bonjour (端口: %d, TXT 项数: %ld)", sessionId.uuidString, port, txtDict.count)
        self.startBonjour(serviceName: serviceName, port: port, txtDict: txtDict)
        self.currentStep = .broadcasting(port: port)
        self.statusMessage = "正在等待系统开发者模式连接..."
    }
    
    fileprivate func handlePin(sessionId: UUID, pin: String) {
        guard self.currentSessionId == sessionId, self.isRunning else { return }
        NSLog("[OnDevicePairing] 🔑 生成 6 位配对 PIN 码: %@", pin)
        self.generatedPIN = pin
        self.currentStep = .pinGenerated(pin: pin)
        self.statusMessage = "请在系统「开发者模式」弹窗中输入 PIN 码: \(pin)"
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        
        // 1. 自动写入剪贴板，方便用户在系统输入框中长按直接粘贴
        UIPasteboard.general.string = pin
        
        // 2. 立即向系统顶部推送高优先级横幅通知（解决用户在「设置」界面看不到 Gnoix 界面的问题）
        let content = UNMutableNotificationContent()
        content.title = "🔑 免电脑配对验证码: \(pin)"
        content.body = "已自动复制到剪贴板！请在系统弹出的配对框中长按粘贴或输入此 6 位 PIN 码。"
        content.sound = .default
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .timeSensitive
        }
        
        let request = UNNotificationRequest(
            identifier: "GnoixPairingPinBanner",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { err in
            if let err = err {
                NSLog("[OnDevicePairing] ⚠️ 推送 PIN 横幅通知失败: %@", err.localizedDescription)
            } else {
                NSLog("[OnDevicePairing] 📣 成功推送配对 PIN 横幅通知: %@", pin)
            }
        }
    }
    
    private func handleSuccess(udid udidStr: String?, deviceName devName: String?, filePath: String) {
        NSLog("[OnDevicePairing] ✅ 配对成功！UDID: %@, 设备名: %@, 文件: %@", udidStr ?? "未知", devName ?? "未知", filePath)
        // 第 0 批 hotd0g：临时配对 plist 用后即删
        defer {
            try? FileManager.default.removeItem(atPath: filePath)
            if self.currentOutPath == filePath { self.currentOutPath = nil }
        }
        
        stopBackgroundKeepAlive()
        
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: filePath))
            let pairing = try PairingFile.parse(from: data, fileName: (filePath as NSString).lastPathComponent, customUDID: udidStr)

            // 仅输出字段是否存在与长度，绝不打印密钥内容
            NSLog("[OnDevicePairing] 📄 配对文件解析完成: bytes=%ld raw=%ld udid=%@ isRemote=%@ pubKey=%ld privKey=%ld altIRK=%ld authorizer=%ld valid=%@",
                  data.count,
                  pairing.rawData?.count ?? -1,
                  pairing.udid,
                  pairing.isRemotePairing ? "true" : "false",
                  pairing.ed25519PublicKeyData?.count ?? -1,
                  pairing.ed25519PrivateKeyData?.count ?? -1,
                  pairing.altIRKData?.count ?? -1,
                  pairing.hostCertificateData?.count ?? -1,
                  pairing.hasValidCredentials ? "true" : "false")

            guard pairing.hasValidCredentials else {
                let msg = "配对文件缺少有效密钥字段（未解析到 RemotePairing 公钥/私钥或 Lockdown 证书），已停止保存"
                NSLog("[OnDevicePairing] ❌ %@", msg)
                self.errorMessage = msg
                self.currentStep = .failure(msg)
                self.statusMessage = msg
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                return
            }

            // 自动保存配对凭证并持久化
            let persisted = AutoSignManager.shared.savePairingFile(pairing)
            guard let activePairing = AutoSignManager.shared.pairingFile,
                  activePairing.hasValidCredentials else {
                let detail = AutoSignManager.shared.pairingPersistenceError
                    ?? PairingCloudBackupManager.shared.lastError
                    ?? SecureStore.lastErrorDescription
                    ?? "未知错误"
                let msg = "配对握手已完成，但凭证保存失败: \(detail)"
                NSLog("[OnDevicePairing] ❌ %@", msg)
                self.errorMessage = msg
                self.currentStep = .failure(msg)
                self.statusMessage = msg
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                return
            }

            let finalUDID = activePairing.udid
            self.currentStep = .success(udid: finalUDID)
            if persisted {
                self.statusMessage = "配对成功！已自动绑定设备 UDID"
            } else {
                let detail = AutoSignManager.shared.pairingPersistenceError ?? "Keychain 写入失败"
                self.statusMessage = "配对成功，但凭证持久化失败（本会话可用，回到前台自动重试）: \(detail)"
                NSLog("[OnDevicePairing] ⚠️ 配对凭证仅保留本会话内存态，等待前台重试持久化: %@", detail)
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)

            // 发送系统横幅通知提示用户配对成功
            let content = UNMutableNotificationContent()
            content.title = "🎉 免电脑配对成功！"
            content.body = persisted
                ? "已成功获取并自动绑定设备配对凭证，免电脑自动化签名功能现已完全就绪。"
                : "已获取配对凭证并在本会话生效；凭证持久化待回到 Gnoix 后自动重试。"
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: "GnoixPairingSuccessBanner",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
        } catch {
            NSLog("[OnDevicePairing] ❌ 解析生成的配对文件失败: %@", error.localizedDescription)
            self.errorMessage = "配对文件生成成功，但读取解析失败: \(error.localizedDescription)"
            self.currentStep = .failure(self.errorMessage!)
            self.statusMessage = self.errorMessage!
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }
    
    // MARK: - Bonjour 广播
    
    private func startBonjour(serviceName: String, port: UInt16, txtDict: [String: Data]) {
        stopBonjour()
        
        self.activeServiceName = serviceName
        self.activeTxtDict = txtDict
        
        // domain 设为空字符串 ""，让系统自动在所有网络接口（本地环回、Wi-Fi 等）以及默认域上广播
        let net = NetService(
            domain: "",
            type: "_remotepairing-pairable-host._tcp.",
            name: serviceName,
            port: Int32(port)
        )
        net.delegate = self
        
        let txtData = NetService.data(fromTXTRecord: txtDict)
        net.setTXTRecord(txtData)
        
        net.schedule(in: .main, forMode: .common)
        net.publish()
        
        self.netService = net
        NSLog("[OnDevicePairing] 📡 已向本地多网卡广播 _remotepairing-pairable-host._tcp. (名: %@, 端口: %d)", serviceName, port)
    }
    
    public func rebroadcastCurrentService() {
        guard let port = self.activePort, case .broadcasting = self.currentStep, let serviceName = self.activeServiceName else { return }
        NSLog("[OnDevicePairing] 🔄 用户手动触发重新广播 Bonjour")
        startBonjour(serviceName: serviceName, port: port, txtDict: self.activeTxtDict)
    }
    
    private func stopBonjour() {
        if let net = netService {
            net.stop()
            net.remove(from: .main, forMode: .common)
            net.delegate = nil
            self.netService = nil
            NSLog("[OnDevicePairing] 🛑 已停止 Bonjour 广播")
        }
    }
    
    // MARK: - 后台多重保活 (原生后台任务 + 静音音频伴音)
    
    private func startBackgroundKeepAlive() {
        stopBackgroundKeepAlive()
        
        // 1. 系统原生 beginBackgroundTask 保活
        backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "GnoixOnDeviceRemotePairing") { [weak self] in
            NSLog("[OnDevicePairing] ⚠️ 系统原生后台任务时间临近耗尽，静音伴音将继续守护进程存活")
        }
        
        // 2. 静音音频后台伴音 (依托 UIBackgroundModes = audio)
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try audioSession.setActive(true)
            
            let wavData = Self.generateSilentWAVData()
            let player = try AVAudioPlayer(data: wavData)
            player.numberOfLoops = -1
            player.volume = 0.0
            player.prepareToPlay()
            player.play()
            self.silentAudioPlayer = player
            NSLog("[OnDevicePairing] 🎵 静音音频后台守护已激活，保障切出 App 时底层 TCP / Bonjour 100% 活跃")
        } catch {
            NSLog("[OnDevicePairing] ⚠️ 激活后台静音伴音失败: %@", error.localizedDescription)
        }
    }
    
    private func stopBackgroundKeepAlive() {
        if let player = silentAudioPlayer {
            player.stop()
            self.silentAudioPlayer = nil
            NSLog("[OnDevicePairing] 🎵 静音音频后台守护已停止")
        }
        
        if backgroundTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskId)
            backgroundTaskId = .invalid
        }
    }
    
    /// 纯内存生成标准的 1 秒静音 WAV 数据，无需任何磁盘文件
    private static func generateSilentWAVData() -> Data {
        let sampleRate: UInt32 = 8000
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        let numSamples: UInt32 = sampleRate * 1 // 1 秒
        let subchunk2Size: UInt32 = numSamples * UInt32(blockAlign)
        let chunkSize: UInt32 = 36 + subchunk2Size
        
        var data = Data()
        data.reserveCapacity(Int(chunkSize + 8))
        
        // "RIFF"
        data.append(contentsOf: "RIFF".utf8)
        var cSize = chunkSize.littleEndian
        data.append(Data(bytes: &cSize, count: 4))
        // "WAVE"
        data.append(contentsOf: "WAVE".utf8)
        // "fmt "
        data.append(contentsOf: "fmt ".utf8)
        var subchunk1Size: UInt32 = UInt32(16).littleEndian
        data.append(Data(bytes: &subchunk1Size, count: 4))
        var audioFormat: UInt16 = UInt16(1).littleEndian // PCM
        data.append(Data(bytes: &audioFormat, count: 2))
        var channels = numChannels.littleEndian
        data.append(Data(bytes: &channels, count: 2))
        var sRate = sampleRate.littleEndian
        data.append(Data(bytes: &sRate, count: 4))
        var bRate = byteRate.littleEndian
        data.append(Data(bytes: &bRate, count: 4))
        var bAlign = blockAlign.littleEndian
        data.append(Data(bytes: &bAlign, count: 2))
        var bits = bitsPerSample.littleEndian
        data.append(Data(bytes: &bits, count: 2))
        // "data"
        data.append(contentsOf: "data".utf8)
        var dSize = subchunk2Size.littleEndian
        data.append(Data(bytes: &dSize, count: 4))
        // 纯 0 的 PCM 静音样本
        data.append(Data(repeating: 0, count: Int(subchunk2Size)))
        
        return data
    }
    
    // MARK: - NetServiceDelegate
    
    public nonisolated func netServiceDidPublish(_ sender: NetService) {
        NSLog("[OnDevicePairing] ✅ Bonjour 服务广播发布成功: %@.%@", sender.name, sender.type)
    }
    
    public nonisolated func netService(_ sender: NetService, didNotPublish errorDict: [String : NSNumber]) {
        NSLog("[OnDevicePairing] ⚠️ Bonjour 服务广播发布失败: %@", errorDict)
    }
}

/// 内部 Session 上下文，防止异步多线程竞争
private final class PairingSessionContext {
    let sessionId: UUID
    weak var service: OnDevicePairingService?
    let outPath: String
    
    init(sessionId: UUID, service: OnDevicePairingService, outPath: String) {
        self.sessionId = sessionId
        self.service = service
        self.outPath = outPath
    }
}
