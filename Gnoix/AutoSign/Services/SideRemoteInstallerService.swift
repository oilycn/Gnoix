import Foundation
import UIKit
import Darwin
import ZIPFoundation
import JavaScriptCore

/// 桌面安装阶段自动返回后台的兜底工具：
/// iOS 26/27 上宿主覆盖安装 (或部分 installation_proxy 安装) 在应用停留前台时可能被 SpringBoard/installd
/// 延迟处理，手动按 Home 后才会继续。这里统一尝试系统私有 suspend + SpringBoardServices 兜底，
/// 并为非宿主应用增加进度停滞看门狗，避免每次都要用户手动退后台。
enum GnoixInstallBackgroundHelper {
    /// 仅在主线程访问，用于保证一次安装只调度一组退后台定时器，避免重复触发。
    private static var autoBGGeneration: Int = 0

    private static func log(_ message: String) {
        NSLog("[SideRemoteInstaller] [InstallBG] %@", message)
        AutoSignManager.log(">>> [安装退后台] \(message)")
    }

    static func scheduleAutoBackground(
        isHostApp: Bool,
        monitorStall: Bool,
        progressProvider: @escaping () -> UInt64 = { 0 }
    ) {
        // 仅宿主自身覆盖更新才允许自动退后台/退出旧进程。
        // 安装第三方应用时必须保持 Gnoix 前台运行，否则会被系统挂起、丢失安装回调，也会让用户误以为宿主被退出。
        guard isHostApp else { return }
        let delay: TimeInterval = 0.12
        DispatchQueue.main.async {
            autoBGGeneration &+= 1
            let generation = autoBGGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard generation == autoBGGeneration else { return }
                let app = UIApplication.shared
                guard app.applicationState == .active else {
                    log("调度检查时应用已不在前台 (state=\(app.applicationState.rawValue))")
                    return
                }
                if !isHostApp && monitorStall && progressProvider() > 0 {
                    // 回调已有进度，说明 installation_proxy 正常推进，无需主动退后台
                    log("检测到 installation_proxy 已有进度回调，取消退后台看门狗")
                    return
                }
                log("开始为\(isHostApp ? "宿主" : "应用")安装自动退后台 (delay=\(delay)s)")
                tryBackground(reason: isHostApp ? "host-first" : "stall-watchdog")
                if isHostApp {
                    // iOS 26/27 与 iPadOS 18 上，宿主进程停留在后台/挂起时覆盖安装不会立即开始；
                    // 必须等旧进程退出，SpringBoard/installd 才会马上接管安装。这里在确认安装请求已送出且
                    // 应用退到后台后主动结束旧进程，彻底消除 30 秒~1 分钟的“回桌面后没反应”等待。
                    waitForBackgroundThenExit(generation: generation, attempt: 0)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    guard generation == autoBGGeneration else { return }
                    guard UIApplication.shared.applicationState == .active else {
                        log("私有退后台已生效，应用已进入后台")
                        return
                    }
                    tryBackground(reason: "retry")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                        guard generation == autoBGGeneration else { return }
                        guard UIApplication.shared.applicationState == .active else {
                            log("重试退后台已生效，应用已进入后台")
                            return
                        }
                        // 公共 API 保底：打开系统设置页会强制当前应用进入后台，安装由后台任务继续完成
                        if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                            log("私有后台方式未生效，打开系统设置页兜底退后台")
                            UIApplication.shared.open(settingsURL, options: [:], completionHandler: nil)
                        }
                    }
                }
            }
        }
    }

    /// 宿主自更新专用：确认系统已把宿主切到后台后，短暂等待安装命令落盘/送达 installation_proxy，
    /// 随即结束旧进程。iOS 只有检测到旧 App 退出后才会立即开始覆盖安装，否则会拖到后台宽限期结束。
    private static func waitForBackgroundThenExit(generation: Int, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            guard generation == autoBGGeneration else { return }
            let app = UIApplication.shared
            if app.applicationState != .active {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    guard generation == autoBGGeneration,
                          UIApplication.shared.applicationState != .active else { return }
                    NSLog("[SideRemoteInstaller] ⏏️ 宿主旧进程已退后台，主动退出以触发系统立即覆盖安装")
                    exit(0)
                }
                return
            }
            if attempt < 20 {
                waitForBackgroundThenExit(generation: generation, attempt: attempt + 1)
            }
        }
    }

    private static func tryBackground(reason: String) {
        let app = UIApplication.shared
        for name in ["suspend", "_suspend"] {
            let sel = NSSelectorFromString(name)
            if app.responds(to: sel) {
                log("调用 UIApplication.\(name) (reason=\(reason))")
                app.perform(sel)
                if app.applicationState != .active {
                    log("UIApplication.\(name) 调用后已离开前台")
                    return
                }
            } else {
                log("UIApplication 不响应 \(name) (reason=\(reason))")
            }
        }
        log("调用 UIControl.suspend (reason=\(reason))")
        UIControl().sendAction(NSSelectorFromString("suspend"), to: app, for: nil)
        if app.applicationState != .active {
            log("UIControl.suspend 调用后已离开前台")
            return
        }
        // SpringBoardServices 兜底：历史版本可通过该私有函数直接将前台应用切到后台
        if let handle = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW),
           let sym = dlsym(handle, "SBSSuspendFrontmostApplication") {
            log("调用 SBSSuspendFrontmostApplication (reason=\(reason))")
            typealias SuspendFn = @convention(c) () -> Void
            let fn = unsafeBitCast(sym, to: SuspendFn.self)
            fn()
            if app.applicationState != .active {
                log("SBSSuspendFrontmostApplication 调用后已离开前台")
                return
            }
        } else {
            log("SBSSuspendFrontmostApplication 不可用 (reason=\(reason))")
        }
        if app.applicationState == .active, let homeURL = URL(string: "sharedapplication://") {
            log("尝试打开 sharedapplication:// (reason=\(reason))")
            app.open(homeURL, options: [:], completionHandler: nil)
        }
    }
}

/// 基于 iOS 17+ 原生 RemotePairing CDTunnel + RSD 协议栈的端内直装引擎
public final class SideRemoteInstallerService {
    public static let shared = SideRemoteInstallerService()

    /// 可选外部诊断日志回调（供 LiveProcess.appex TXMHelper 将连接各阶段写入 container_boot.log）
    public var diagnosticLogSink: ((String) -> Void)?

    private func emitDiag(_ msg: String) {
        NSLog("[SideRemoteInstaller] %@", msg)
        diagnosticLogSink?(msg)
    }
    
    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?
    /// CoreDeviceProxy 隧道期间必须持续回答 lockdownd 的 Marco/Polo，否则系统会挂断隧道。
    private var heartbeat: LockdownHeartbeat?
    /// RemotePairing RSD 调试通道期间保持轻量 Marco/Polo 心跳，防止长时调试（如模拟器 JIT）被 remoted/lockdownd 挂断。
    private var rsdDebugHeartbeat: RSDDebugHeartbeatKeepAlive?
    private let connectionLock = NSRecursiveLock()
    private let staleCheckQueue = DispatchQueue(label: "cn.oily.Gnoix.tunnel.staleCheck", qos: .utility)
    private var lastConnectFailTime: Date?
    private var lastConnectFailError: Error?
    private var lastConnectedPairingUDID: String?
    private var connectedDeviceIP: String?
    /// 会话级已拒凭证签名缓存（受 connectionLock 保护），避免同次操作重复撞 InvalidHostID
    private var rejectedLockdownSignature: String?
    private var rejectedRemoteSignature: String?
    /// 记录宿主进入后台的时间：从后台返回并超过 5 秒时主动丢弃可能僵死的 RSD 持久隧道，避免下次连接卡 8 秒超时。
    private var appBackgroundedAt: Date?
    /// 正在执行的安装操作数。安装期间网络切换 / 心跳退出只能标记失效，
    /// 不能在后台释放仍被 AFC、installation_proxy 或 RSD 使用的原生句柄。
    private var activeInstallOperations: Int = 0
    
    public static let rsdPort: UInt16 = 49152
    public static let lockdownPort: UInt16 = 62078
    
    private init() {
        RemotePairingPortDiscoverer.shared.start()
        
        // 监听应用切回前台与活跃状态：主动清理旧隧道 FFI 缓存，杜绝「先开 Gnoix 后开 VPN」导致的旧 Socket 54 ConnectionReset 错误
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppForegroundOrNetworkChange),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppForegroundOrNetworkChange),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        
        _ = SideFFI.logInit?({ _, msg in
            guard let msg = msg else { return }
            let log = String(cString: msg)
            let trimmed = log.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty ||
               trimmed.hasPrefix("DEBUG") ||
               trimmed.hasPrefix("TRACE") ||
               trimmed.contains("idevice::") ||
               trimmed.contains("hyper_util") ||
               trimmed.contains("jktcp::adapter") ||
               trimmed.contains("recv_rppairing") ||
               trimmed.contains("Read dictionary") ||
               trimmed.contains("DeviceCertificate") ||
               trimmed.contains("attemptPairVerify") ||
               trimmed.contains("Freeing provider") ||
               trimmed.contains("tunnel dial: opening") {
                return
            }
            // 仅输出关键提示与异常
            if trimmed.contains("ERROR") || trimmed.contains("failed") || trimmed.contains("panic") {
                NSLog("[SideRust] ⚠️ %s", msg)
            }
        }, nil)
    }
    
    public var isConnected: Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        return adapter != nil && handshake != nil
    }
    
    public func disconnect() {
        connectionLock.lock()
        self.lastConnectFailTime = nil
        self.lastConnectFailError = nil
        let oldHandshake = self.handshake
        let oldAdapter = self.adapter
        let oldRsdHeartbeat = self.rsdDebugHeartbeat
        self.handshake = nil
        self.adapter = nil
        self.rsdDebugHeartbeat = nil
        self.connectedDeviceIP = nil

        // 若存在活跃的常驻 TXM 调试会话，保留旧隧道句柄与心跳直到最后一个 TXM 会话结束再释放，
        // 避免无关的 AFC/安装重连把正在运行的游戏/模拟器 JIT 调试通道连带踢断。
        let keepAliveForTXM = retainTunnelIfTXMActive(
            adapter: oldAdapter,
            handshake: oldHandshake,
            rsdHeartbeat: oldRsdHeartbeat
        )
        let oldLockdownHeartbeat: LockdownHeartbeat?
        if !keepAliveForTXM {
            oldLockdownHeartbeat = self.heartbeat
            self.heartbeat = nil
        } else {
            oldLockdownHeartbeat = nil
        }
        connectionLock.unlock()

        if !keepAliveForTXM {
            oldLockdownHeartbeat?.stop()
            oldRsdHeartbeat?.stop()
            if let oldHandshake {
                SideFFI.rsdHandshakeFree(oldHandshake)
            }
            if let oldAdapter {
                SideFFI.adapterFree(oldAdapter)
            }
        } else if oldAdapter == nil || oldHandshake == nil {
            oldRsdHeartbeat?.stop()
        }
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
        disconnect()
    }

    private func beginInstallOperation() {
        connectionLock.lock()
        activeInstallOperations += 1
        connectionLock.unlock()
    }

    private func endInstallOperation() {
        connectionLock.lock()
        activeInstallOperations = max(0, activeInstallOperations - 1)
        connectionLock.unlock()
    }

    private var hasActiveInstallOperation: Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        return activeInstallOperations > 0
    }

    /// 与 beginInstallOperation 共用 connectionLock 原子判定，避免“刚检查完空闲、安装随即开始”的竞态。
    @discardableResult
    private func disconnectIfNoActiveInstall() -> Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        guard activeInstallOperations == 0 else { return false }
        disconnect()
        return true
    }
    
    @objc @MainActor private func handleAppDidEnterBackground() {
        connectionLock.lock()
        self.appBackgroundedAt = Date()
        connectionLock.unlock()
    }

    @objc @MainActor private func handleAppForegroundOrNetworkChange() {
        // 清除失败冷却计时，并在后台校验当前持久隧道是否依然健康；
        // 健康隧道保持持久保活，已被飞行模式/切网打断的死隧道则自动清理，避免必须重启 App。
        connectionLock.lock()
        self.lastConnectFailTime = nil
        self.lastConnectFailError = nil
        let bgAt = self.appBackgroundedAt
        self.appBackgroundedAt = nil
        let hadTunnel = (self.adapter != nil || self.handshake != nil)
        self.connectionLock.unlock()
        // Android/iPadOS 18 RSD 常见：应用在后台停留后 RSD 持久隧道表面存活、实际 adapter 已关闭，
        // 下次 afc_client_connect_rsd 会阻塞约 8 秒才报超时。超过 5 秒的后台返回后主动重建，换取后续秒级连接。
        if let bgAt = bgAt, hadTunnel, Date().timeIntervalSince(bgAt) > 5.0 {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let isBusy = AutoSignManager.shared.isProcessing
                    || AutoSignManager.shared.cellularGlitchStep != .idle
                if !isBusy, !self.hasActiveInstallOperation {
                    NSLog("[SideRemoteInstaller] 🔄 应用从后台返回，主动重建可能僵死的 RSD 持久隧道")
                    _ = self.disconnectIfNoActiveInstall()
                }
            }
        }
        invalidateIfStaleAfterNetworkChange()
    }

    /// 检查当前连接目标 IP 与心跳是否仍有效（不可在持锁状态下长时间阻塞调用）
    private func isTunnelEndpointStale(ip: String?, heartbeat: LockdownHeartbeat?, timeoutSeconds: Double) -> Bool {
        if let heartbeat, !heartbeat.isAlive {
            return true
        }
        guard let ip, !ip.isEmpty else {
            return false
        }
        if ip.hasPrefix("::ffff:") {
            let v4 = String(ip.dropFirst("::ffff:".count))
            let activeV4s = Set(NetworkInterface.directLockdownCandidates().map(\.address))
            if !activeV4s.contains(v4) {
                return true
            }
        }
        return !LoopbackVPNManager.isHostPortReachable(host: ip, ports: [Int(Self.lockdownPort), Int(Self.rsdPort)], timeoutSeconds: timeoutSeconds)
    }

    /// 网络变化或切回前台时异步清理已失效的旧隧道/心跳（不打断正在进行中的签名/断网卡点流程，也不误断开健康隧道）
    public func invalidateIfStaleAfterNetworkChange() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let isBusy = AutoSignManager.shared.isProcessing
                || AutoSignManager.shared.cellularGlitchStep != .idle
            self.staleCheckQueue.async { [weak self] in
                guard let self else { return }
                self.connectionLock.lock()
                self.lastConnectFailTime = nil
                self.lastConnectFailError = nil
                let hasTunnel = (self.adapter != nil || self.handshake != nil || self.heartbeat != nil)
                let currentIP = self.connectedDeviceIP
                let currentHeartbeat = self.heartbeat
                self.connectionLock.unlock()

                // 安装期间不重启 Bonjour 浏览器，也不释放任何正在使用的资源。
                guard !isBusy, !self.hasActiveInstallOperation else { return }
                RemotePairingPortDiscoverer.shared.invalidateAndRefresh()
                guard hasTunnel else { return }

                if self.isTunnelEndpointStale(ip: currentIP, heartbeat: currentHeartbeat, timeoutSeconds: 0.2) {
                    NSLog("[SideRemoteInstaller] 🔄 检测到网络变更后旧隧道/心跳已失效 (%@)，自动清理待重建", currentIP ?? "未知")
                    _ = self.disconnectIfNoActiveInstall()
                }
            }
        }
    }
    
    // MARK: - 错误类型包装
    public struct FFIError: LocalizedError, CustomStringConvertible {
        public let code: Int32
        public let subCode: Int32
        public let message: String
        
        public var isPairVerifyExpiredOrMismatched: Bool {
            let lower = message.lowercased()
            return lower.contains("early eof") ||
                   lower.contains("unexpectedeof") ||
                   lower.contains("pair-verify") ||
                   lower.contains("pair_verify")
        }
        
        /// 设备端已不存在该 HostID 的信任记录。Windows 上最常见的是重新插回数据线时旧版 GnoixPair
        /// 未把新记录写入本机 usbmuxd；重试其它端口必然同样失败。
        public var isInvalidHostID: Bool {
            let lower = message.lowercased()
            return lower.contains("invalidhostid") || lower.contains("invalid host id")
        }
        
        public var isConnectionResetOrVPNInterference: Bool {
            let lower = message.lowercased()
            return lower.contains("connection reset by peer") ||
                   lower.contains("connectionreset") ||
                   lower.contains("code: 54") ||
                   lower.contains("code 54") ||
                   lower.contains("os { code: 54")
        }
        
        public var isConnectionRefused: Bool {
            let lower = message.lowercased()
            return lower.contains("connection refused") ||
                   lower.contains("connectionrefused") ||
                   lower.contains("code: 61") ||
                   lower.contains("code 61") ||
                   lower.contains("os { code: 61")
        }
        
        public var isTimeoutOrUnreachable: Bool {
            let lower = message.lowercased()
            return lower.contains("operation timed out") ||
                   lower.contains("timedout") ||
                   lower.contains("timed out") ||
                   lower.contains("no route to host") ||
                   lower.contains("code: 60") ||
                   lower.contains("code: 65")
        }
        
        public var isBundleIDConflictOrInvalid: Bool {
            let lower = message.lowercased()
            return lower.contains("0xe8008018") ||
                   lower.contains("0xe8008020") ||
                   lower.contains("0xe8008022") ||
                   lower.contains("applicationalreadyinstalled") ||
                   lower.contains("bundleidentifierconflict") ||
                   lower.contains("duplicateidentifier") ||
                   lower.contains("mismatchedapplicationidentifierentitlement")
        }
        
        public var isProvisioningProfileOrEntitlementsError: Bool {
            let lower = message.lowercased()
            return lower.contains("0xe8008015") ||
                   lower.contains("0xe8008016") ||
                   lower.contains("applicationverificationfailed") ||
                   lower.contains("validentitlements") ||
                   lower.contains("provisioning profile")
        }
        
        public var isInvalidService: Bool {
            let lower = message.lowercased()
            return lower.contains("invalidservice") || lower.contains("invalid service")
        }
        
        public var errorDescription: String? {
            if isInvalidHostID {
                return "配对凭证已失效 (InvalidHostID)，请清除后用 GnoixPair 重新生成并导入。"
            }
            if isConnectionResetOrVPNInterference {
                return "连接被重置 (Connection reset)。请连 Wi-Fi/热点（免 VPN），或开启 10.7.0.1 回环 VPN 后重试。"
            }
            if isPairVerifyExpiredOrMismatched {
                return "配对校验失败 (early eof)，请重新导入当前设备的配对文件。"
            }
            if isConnectionRefused {
                return "本地连接被拒绝，请解锁屏幕并确认 Wi-Fi/热点或回环 VPN 正常。"
            }
            if isTimeoutOrUnreachable {
                return "本地连接超时或不可达，请确认 Wi-Fi/热点或 10.7.0.1 回环 VPN。"
            }
            if isBundleIDConflictOrInvalid {
                return "Bundle ID 冲突或无效。\n\n若桌面已存在同 Bundle ID 但不同签名的旧版应用，请先在桌面卸载该应用后重试。"
            }
            // 该分支必须先于通用描述文件/签名错误判断：staged 切换失败的原始错误里可能同时带 "provisioning profile" 字样
            if message.localizedCaseInsensitiveContains("staged background update") {
                return "IPA 已传完并进入系统 installd 覆盖切换阶段，但 make staged background update live 失败。\n\n常见原因：原应用或扩展签名结构/配置与已安装版本冲突（例如 LiveContainer 的 LiveProcess 扩展）、跨源覆盖受限或进程占用。\n建议先彻底关闭目标 App 后重试，或在「安装设置」里尝试移除扩展 / 备份数据后卸载旧版再安装。\n\n原始错误：\(message) (code=\(code), sub=\(subCode))"
            }
            if isProvisioningProfileOrEntitlementsError {
                return "应用签名或描述文件校验未通过 (0xe8008015 / 0xe8008016)。\n\n原始错误：\(message) (code=\(code), sub=\(subCode))\n\n请检查当前设备 UDID 是否匹配，或该应用是否包含免费个人证书不支持的权限。"
            }
            if isInvalidService {
                return "当前 iOS 系统不支持该远程隧道子服务 (InvalidService)，系统将自动尝试兼容通道。"
            }
            return "系统安装通信异常 (状态码: \(code), 子码: \(subCode))：\(message)。\n\n建议检查本机直连 / 10.7.0.1 回环 VPN 状态或重新导入设备配对文件。"
        }
        public var description: String { errorDescription ?? "" }
    }
    
    private func ffiError(_ err: UnsafeMutablePointer<IdeviceFfiError>?, _ fallback: String) -> FFIError? {
        guard let err = err else { return nil }
        let rawAddr = UInt(bitPattern: err)
        // 在 64 位 iOS 上，合法堆对象内存地址位于 0x100000000 以上 (4GB 以上)
        // 任何小于 0x100000000 或者等于 0xffffffff / 0xffffffffffffffff 都是非法的标量错误码，绝不能当指针解引用
        if rawAddr < 0x100000000 || rawAddr == UInt(bitPattern: -1) || (rawAddr & 0xffffffff) == 0xffffffff {
            let intCode = Int32(truncatingIfNeeded: rawAddr)
            if intCode == 0 { return nil }
            if diagnosticLogSink != nil {
                diagnosticLogSink?("FFI失败[\(fallback)] scalarCode=\(intCode)")
            }
            return FFIError(code: intCode, subCode: 0, message: "\(fallback) (状态码: \(intCode))")
        }
        let code = err.pointee.code
        let sub = err.pointee.sub_code
        let msg = err.pointee.message.flatMap { String(validatingUTF8: $0) } ?? fallback
        SideFFI.ideviceErrorFree?(err)
        let finalMsg = msg.isEmpty ? fallback : msg
        if diagnosticLogSink != nil {
            diagnosticLogSink?("FFI失败[\(fallback)] code=\(code) sub=\(sub) msg=\(finalMsg)")
        }
        return FFIError(code: code, subCode: sub, message: finalMsg)
    }
    
    private func check(_ err: UnsafeMutablePointer<IdeviceFfiError>?, _ fallback: String) throws {
        if let error = ffiError(err, fallback) { throw error }
    }
    
    private func fail(_ message: String) -> FFIError {
        return FFIError(code: -1, subCode: 0, message: message)
    }

    private func isInvalidHostIDError(_ error: Error) -> Bool {
        if let ffi = error as? FFIError { return ffi.isInvalidHostID }
        return error.localizedDescription.lowercased().contains("invalidhostid")
    }

    private func lockdownSignature(for pairing: PairingFile) -> String {
        "\(pairing.udid)|\(pairing.hostID ?? "")"
    }

    private func remoteSignature(for pairing: PairingFile) -> String {
        "\(pairing.udid)|\(pairing.remoteIdentifier ?? "")"
    }

    public func resetRejectedCredentialCache() {
        connectionLock.lock()
        rejectedLockdownSignature = nil
        rejectedRemoteSignature = nil
        connectionLock.unlock()
    }

    public func isLockdownRejected(for pairing: PairingFile) -> Bool {
        guard pairing.hasLockdownCredentials else { return false }
        let sig = lockdownSignature(for: pairing)
        connectionLock.lock()
        let hit = (rejectedLockdownSignature == sig)
        connectionLock.unlock()
        return hit
    }

    private func isRemoteRejected(for pairing: PairingFile) -> Bool {
        guard pairing.hasRemotePairingCredentials else { return false }
        let sig = remoteSignature(for: pairing)
        connectionLock.lock()
        let hit = (rejectedRemoteSignature == sig)
        connectionLock.unlock()
        return hit
    }

    private func flagLockdownCredentialRejected(pairing: PairingFile) {
        let sig = lockdownSignature(for: pairing)
        connectionLock.lock()
        rejectedLockdownSignature = sig
        connectionLock.unlock()
        guard !Bundle.main.bundlePath.hasSuffix(".appex") else { return }
        Task { @MainActor in
            AutoSignManager.shared.markLockdownCredentialRejected()
        }
    }

    private func flagRemoteCredentialRejected(pairing: PairingFile) {
        let sig = remoteSignature(for: pairing)
        connectionLock.lock()
        rejectedRemoteSignature = sig
        connectionLock.unlock()
        guard !Bundle.main.bundlePath.hasSuffix(".appex") else { return }
        Task { @MainActor in
            AutoSignManager.shared.markRemoteCredentialRejected()
        }
    }

    private func flagPairingCredentialRejected() {
        // App Extension（如 LiveProcess.appex 的 TXM 辅助进程）不触碰宿主 AutoSignManager.shared
        guard !Bundle.main.bundlePath.hasSuffix(".appex") else { return }
        Task { @MainActor in
            AutoSignManager.shared.markPairingCredentialRejected()
        }
    }
    
    // MARK: - 网络接口探测
    private func getTunnelHostCandidates() -> [String] {
        NetworkInterface.lanIPv4Entries().map(\.address)
    }
    
    // MARK: - 建立 iOS 17+ RemotePairing CDTunnel 隧道
    private func connectRemotePairing(deviceIP: String, pairingFilePath: String, hostname: String, port: UInt16 = SideRemoteInstallerService.rsdPort, extraHosts: [String] = []) throws {
        var pf: OpaquePointer?
        try pairingFilePath.withCString { p in
            try check(SideFFI.rpPairingFileRead(p, &pf), "无法读取 RemotePairing 凭证: \(pairingFilePath)")
        }
        guard let pairingFile = pf else { throw fail("配对文件指针为空") }
        defer { SideFFI.rpPairingFileFree?(pairingFile) }
        
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard deviceIP.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            throw fail("非法的设备 IP 地址: \(deviceIP)")
        }
        
        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        var failureKind = TunnelFailureNone
        
        // 将候选本机 IP 列表 (10.7.0.1, Wi-Fi IP, 127.0.0.1 等) 传给 extra_hosts，确保 createListener 第二阶段 CDTunnel 端口在任何虚拟网卡/局域网路由下均能连通
        let cHostDuplicates: [UnsafeMutablePointer<CChar>?] = extraHosts.map { strdup($0) }
        defer {
            for ptr in cHostDuplicates {
                if let ptr { free(ptr) }
            }
        }
        let constHostPointers: [UnsafePointer<CChar>?] = cHostDuplicates.map { $0.map { UnsafePointer($0) } }
        
        let err: UnsafeMutablePointer<IdeviceFfiError>?
        if let multihostFn = SideFFI.tunnelCreateRppairingMultihost {
            err = withUnsafePointer(to: &addr) { aptr in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    hostname.withCString { host in
                        constHostPointers.withUnsafeBufferPointer { extraBuf in
                            multihostFn(
                                sa, socklen_t(MemoryLayout<sockaddr_in>.stride),
                                host, pairingFile, nil, nil,
                                extraBuf.baseAddress, UInt(extraBuf.count), &failureKind,
                                &newAdapter, &newHandshake
                            )
                        }
                    }
                }
            }
        } else if let rppairingFn = SideFFI.tunnelCreateRppairing {
            err = withUnsafePointer(to: &addr) { aptr in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    hostname.withCString { host in
                        rppairingFn(
                            sa, socklen_t(MemoryLayout<sockaddr_in>.stride),
                            host, pairingFile, nil, nil,
                            &newAdapter, &newHandshake
                        )
                    }
                }
            }
        } else {
            throw fail("底层 RemotePairing 隧道引擎未就绪")
        }
        
        if let raw = ffiError(err, "tunnel_create_rppairing 握手失败") {
            NSLog("[SideRemoteInstaller] CDTunnel 握手失败 (failureKind=%u): %@", failureKind.rawValue, raw.description)
            throw raw
        }
        
        guard newAdapter != nil, newHandshake != nil else {
            throw fail("创建隧道未返回有效句柄")
        }
        
        disconnect()
        self.adapter = newAdapter
        self.handshake = newHandshake
        self.connectedDeviceIP = deviceIP
        NSLog("[SideRemoteInstaller] 🎉 iOS 17+ RemotePairing CDTunnel 隧道已成功建立 (%@:%d)！", deviceIP, port)
    }
    
    // MARK: - 本地回环/虚拟网卡动态高端口 (49152..65535) 极速并发自愈探测器
    /// 当 Bonjour 广播被 VPN 虚拟网卡或路由器 AP 隔离阻断时，直接在本机回环/LocalDevVPN 地址上毫秒级扫描开放的 RPPairing 端口
    private func scanLocalDynamicRemotePairingPorts(on host: String, excluding: Set<UInt16>, maxResults: Int = 4) -> [UInt16] {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            return []
        }
        
        var foundPorts: [UInt16] = []
        let batchSize = 96
        let startPort = 49152
        let endPort = 65535
        var current = startPort
        
        while current <= endPort && foundPorts.count < maxResults {
            let batchEnd = min(current + batchSize - 1, endPort)
            var sockets: [(fd: Int32, port: UInt16)] = []
            sockets.reserveCapacity(batchSize)
            
            for p in current...batchEnd {
                let port = UInt16(p)
                if port == Self.lockdownPort || excluding.contains(port) { continue }
                
                let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
                guard sock >= 0 else { continue }
                
                var noSigPipe: Int32 = 1
                _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                
                let flags = fcntl(sock, F_GETFL, 0)
                _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
                
                var targetAddr = addr
                targetAddr.sin_port = port.bigEndian
                
                let res = withUnsafePointer(to: &targetAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                
                if res == 0 {
                    foundPorts.append(port)
                    Darwin.close(sock)
                } else if errno == EINPROGRESS {
                    sockets.append((sock, port))
                } else {
                    Darwin.close(sock)
                }
            }
            
            if !sockets.isEmpty {
                var pfds: [pollfd] = sockets.map { pollfd(fd: $0.fd, events: Int16(POLLOUT), revents: 0) }
                // 本地 10.7.0.1 / 局域网本机回环延迟 < 1ms，5ms 足以完成内核 SYN-ACK 判定
                let pollRes = Darwin.poll(&pfds, nfds_t(pfds.count), 5)
                if pollRes > 0 {
                    for i in 0..<pfds.count {
                        let rev = pfds[i].revents
                        if (rev & Int16(POLLOUT)) != 0 && (rev & Int16(POLLERR | POLLHUP)) == 0 {
                            var err: Int32 = 0
                            var errLen = socklen_t(MemoryLayout<Int32>.size)
                            if getsockopt(sockets[i].fd, SOL_SOCKET, SO_ERROR, &err, &errLen) == 0 && err == 0 {
                                foundPorts.append(sockets[i].port)
                            }
                        }
                    }
                }
                for item in sockets {
                    Darwin.close(item.fd)
                }
            }
            
            current = batchEnd + 1
        }
        
        if !foundPorts.isEmpty {
            NSLog("[SideRemoteInstaller] ⚡️ 本地高端口自愈扫描在 %@ 上发现开放端口: %@", host, foundPorts.map { String($0) }.joined(separator: ", "))
        }
        return foundPorts
    }
    
    // MARK: - 建立 CoreDeviceProxy (Lockdown 双向证书隧道)
    /// 支持 IPv4 与 IPv4-mapped IPv6（::ffff:<en0/bridge100>）构造 IDevice TCP Provider。
    /// 注意：ideviceTcpProviderNew 返回 nil（成功）时接管 pairingFile 所有权，调用方不得再次 free。
    private func makeTcpProvider(
        deviceIP: String,
        pairingFile: OpaquePointer,
        label: String
    ) throws -> (provider: OpaquePointer?, error: UnsafeMutablePointer<IdeviceFfiError>?) {
        var provider: OpaquePointer?
        if deviceIP.contains(":") {
            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = 0
            guard deviceIP.withCString({ inet_pton(AF_INET6, $0, &addr6.sin6_addr) }) == 1 else {
                throw fail("非法的设备 IPv6 地址: \(deviceIP)")
            }
            let err = withUnsafePointer(to: &addr6) { aptr in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    label.withCString { lbl in
                        SideFFI.ideviceTcpProviderNew(sa, pairingFile, lbl, &provider)
                    }
                }
            }
            return (provider, err)
        } else {
            var addr4 = sockaddr_in()
            addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr4.sin_family = sa_family_t(AF_INET)
            addr4.sin_port = 0
            guard deviceIP.withCString({ inet_pton(AF_INET, $0, &addr4.sin_addr) }) == 1 else {
                throw fail("非法的设备 IP: \(deviceIP)")
            }
            let err = withUnsafePointer(to: &addr4) { aptr in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    label.withCString { lbl in
                        SideFFI.ideviceTcpProviderNew(sa, pairingFile, lbl, &provider)
                    }
                }
            }
            return (provider, err)
        }
    }

    private func connectCoreDeviceProxy(deviceIP: String, pairingFilePath: String, hostname: String) throws {
        var pf: OpaquePointer?
        try pairingFilePath.withCString { p in
            try check(SideFFI.idevicePairingFileRead(p, &pf), "无法读取 Lockdown 凭证: \(pairingFilePath)")
        }
        guard let pairingFile = pf else { throw fail("Lockdown 凭证句柄为空") }
        emitDiag("idevice_pairing_file_read OK (\(deviceIP))")
        var pairingFileOwned = true
        defer { if pairingFileOwned { SideFFI.idevicePairingFileFree(pairingFile) } }

        let (provider, providerError) = try makeTcpProvider(deviceIP: deviceIP, pairingFile: pairingFile, label: hostname)
        if providerError == nil { pairingFileOwned = false }
        try check(providerError, "idevice_tcp_provider_new 失败")
        guard let provider else { throw fail("Lockdown provider 为空") }
        emitDiag("idevice_tcp_provider_new OK (\(deviceIP))")
        defer { SideFFI.ideviceProviderFree(provider) }
        
        // iOS 只保留一个 pairing heartbeat：先停掉旧的，再用当前 provider 新建并回答 Marco/Polo。
        // 没有 heartbeat 时，CoreDeviceProxy 完成 TLS 后会在 tunnel 请求上被 lockdownd 直接挂断。
        // iOS 17.0 ~ 17.3 根本没有 CoreDeviceProxy 服务，跳过 heartbeat 等待，直接快速失败并降级。
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let supportsCoreDeviceProxy = (osVer.majorVersion > 17)
            || (osVer.majorVersion == 17 && osVer.minorVersion >= 4)
        heartbeat?.stop()
        heartbeat = nil
        let newHeartbeat = supportsCoreDeviceProxy ? startHeartbeat(provider, deviceIP: deviceIP) : nil
        emitDiag("heartbeat_connect \(newHeartbeat != nil ? "OK" : "nil/skipped") (\(deviceIP))")

        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        do {
            try check(SideFFI.tunnelCreateUsb(provider, &newAdapter, &newHandshake), "CoreDeviceProxy 隧道连接失败")
            guard newAdapter != nil, newHandshake != nil else {
                throw fail("CoreDeviceProxy 未返回有效句柄")
            }
            emitDiag("tunnel_create_usb OK (\(deviceIP))")
        } catch {
            emitDiag("tunnel_create_usb FAIL (\(deviceIP)): \(error.localizedDescription)")
            newHeartbeat?.stop()
            throw error
        }

        disconnect()
        self.adapter = newAdapter
        self.handshake = newHandshake
        self.heartbeat = newHeartbeat
        self.connectedDeviceIP = deviceIP
        NSLog("[SideRemoteInstaller] 🎉 CoreDeviceProxy Lockdown 隧道已成功建立！")
    }

    /// 启动并等待 lockdownd 的首个 Marco；失败时返回 nil，调用方仍继续尝试隧道（与 SideInstaller 行为一致）。
    private func startHeartbeat(_ provider: OpaquePointer, deviceIP: String) -> LockdownHeartbeat? {
        guard let connect = SideFFI.heartbeatConnect else {
            NSLog("[SideRemoteInstaller] ⚠️ IDevice 未导出 heartbeat_connect，CoreDeviceProxy 可能被系统挂断")
            return nil
        }
        var client: OpaquePointer?
        let errPtr = connect(provider, &client)
        if let err = ffiError(errPtr, "heartbeat_connect failed") {
            NSLog("[SideRemoteInstaller] ⚠️ lockdownd heartbeat 启动失败: %@", err.description)
            return nil
        }
        guard let client else { return nil }
        let hb = LockdownHeartbeat(client: client, deviceIP: deviceIP)
        hb.onUnexpectedExit = { [weak self, weak hb] in
            guard let self, let exitedHB = hb else { return }
            self.connectionLock.lock()
            let isCurrent = (self.heartbeat === exitedHB)
            self.connectionLock.unlock()
            if isCurrent {
                NSLog("[SideRemoteInstaller] 🔄 lockdownd 心跳意外断开 (%@)，自动清理失效隧道待重建", deviceIP)
                _ = self.disconnectIfNoActiveInstall()
            }
        }
        if !hb.waitUntilAnswered(timeout: 5.0) {
            NSLog("[SideRemoteInstaller] ⚠️ lockdownd heartbeat 5 秒内未收到首个 Marco，仍继续尝试隧道")
        }
        return hb
    }

    // MARK: - 开发者磁盘镜像 (DDI) 检测与挂载 (iOS 17.4+ RSD)
    /// 查询当前设备是否已挂载目标变体的开发者镜像。
    public func isDeveloperDiskImageMounted(pairing: PairingFile, variant: GnoixDDIImageVariant) throws -> Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        try ensureConnected(pairing: pairing)
        guard let adapter = self.adapter, let handshake = self.handshake else {
            throw fail("RemotePairing / CoreDeviceProxy 隧道未建立，无法查询 DDI 状态")
        }

        switch variant {
        case .cryptex:
            guard let installedFn = SideFFI.cryptexdInstalledDdi,
                  let freeFn = SideFFI.cryptexdFreeInstalledCryptex else {
                throw fail("当前 IDevice 框架缺少 cryptexd_installed_ddi 符号，请更新宿主内置 IDevice.framework")
            }
            var installed: OpaquePointer?
            try check(installedFn(adapter, handshake, &installed), "查询 Cryptex DDI 状态失败")
            if let installed {
                freeFn(installed)
                return true
            }
            return false

        case .personalized:
            guard let connectFn = SideFFI.imageMounterConnectRsd,
                  let freeFn = SideFFI.imageMounterFree,
                  let copyFn = SideFFI.imageMounterCopyDevices else {
                throw fail("当前 IDevice 框架缺少 image_mounter 符号，请更新宿主内置 IDevice.framework")
            }
            var client: OpaquePointer?
            try check(connectFn(adapter, handshake, &client), "连接 image_mounter 服务失败")
            guard let client else { throw fail("image_mounter 客户端句柄为空") }
            defer { freeFn(client) }

            var devices: UnsafeMutablePointer<plist_t?>?
            var count = 0
            if let err = ffiError(copyFn(client, &devices, &count), "查询 image_mounter 已挂载镜像失败") {
                // 14 = GetProhibited / 29 = ImageNotMounted：无镜像挂载
                if err.code == 14 || err.code == 29 {
                    if let devices {
                        SideFFI.ideviceDataFree?(
                            UnsafeMutableRawPointer(devices).assumingMemoryBound(to: UInt8.self),
                            0
                        )
                    }
                    return false
                }
                throw err
            }
            defer {
                if let devices {
                    if count > 0 {
                        for idx in 0..<count {
                            if let node = devices[idx] {
                                SideFFI.plistFree(node)
                            }
                        }
                    }
                    SideFFI.ideviceDataFree?(
                        UnsafeMutableRawPointer(devices).assumingMemoryBound(to: UInt8.self),
                        UInt(count * MemoryLayout<plist_t?>.stride)
                    )
                }
            }
            return count > 0
        }
    }

    /// 通过当前 RSD 隧道挂载开发者镜像。
    public func mountDeveloperDiskImage(
        pairing: PairingFile,
        variant: GnoixDDIImageVariant,
        assetDirectory: String
    ) throws {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        try ensureConnected(pairing: pairing)
        guard let adapter = self.adapter, let handshake = self.handshake else {
            throw fail("RemotePairing / CoreDeviceProxy 隧道未建立，无法挂载 DDI")
        }

        let fm = FileManager.default
        switch variant {
        case .cryptex:
            guard let loadFn = SideFFI.cryptex1AssetsLoad,
                  let freeAssetsFn = SideFFI.cryptex1AssetsFree,
                  let installFn = SideFFI.cryptexdInstallDdi,
                  let freeInstalledFn = SideFFI.cryptexdFreeInstalledCryptex else {
                throw fail("当前 IDevice 框架缺少 Cryptex DDI 安装符号，请更新宿主内置 IDevice.framework")
            }
            var assets: OpaquePointer?
            try check(loadFn(assetDirectory, &assets), "读取 Cryptex DDI 资源失败")
            guard let assets else { throw fail("Cryptex DDI 资源句柄为空") }
            defer { freeAssetsFn(assets) }

            var installed: OpaquePointer?
            let installErr = installFn(adapter, handshake, assets, &installed)
            if let installed {
                freeInstalledFn(installed)
            }
            try check(installErr, "安装 Cryptex DDI 失败")
            NSLog("[SideRemoteInstaller] ✅ Cryptex DDI 安装成功 (%@)", assetDirectory)

        case .personalized:
            guard let connectFn = SideFFI.imageMounterConnectRsd,
                  let freeFn = SideFFI.imageMounterFree,
                  let mountFn = SideFFI.imageMounterMountPersonalizedRsd else {
                throw fail("当前 IDevice 框架缺少 image_mounter_mount_personalized_rsd 符号，请更新宿主内置 IDevice.framework")
            }
            let base = URL(fileURLWithPath: assetDirectory, isDirectory: true)
            let imageURL = base.appendingPathComponent("Image.dmg")
            let trustURL = base.appendingPathComponent("Image.dmg.trustcache")
            let manifestURL = base.appendingPathComponent("BuildManifest.plist")
            guard fm.fileExists(atPath: imageURL.path),
                  fm.fileExists(atPath: trustURL.path),
                  fm.fileExists(atPath: manifestURL.path) else {
                throw fail("Personalized DDI 资源文件不完整：\(assetDirectory)")
            }
            let imageData = try Data(contentsOf: imageURL, options: .mappedIfSafe)
            let trustData = try Data(contentsOf: trustURL, options: .mappedIfSafe)
            let manifestData = try Data(contentsOf: manifestURL, options: .mappedIfSafe)
            guard !imageData.isEmpty, !trustData.isEmpty, !manifestData.isEmpty else {
                throw fail("Personalized DDI 资源为空")
            }

            let uniqueChipID = try queryUniqueChipIDLocked(adapter: adapter, handshake: handshake)
            var client: OpaquePointer?
            try check(connectFn(adapter, handshake, &client), "连接 image_mounter 服务失败")
            guard let client else { throw fail("image_mounter 客户端句柄为空") }
            defer { freeFn(client) }

            let err = imageData.withUnsafeBytes { imageBuf -> UnsafeMutablePointer<IdeviceFfiError>? in
                trustData.withUnsafeBytes { trustBuf in
                    manifestData.withUnsafeBytes { manifestBuf in
                        mountFn(
                            client,
                            adapter,
                            handshake,
                            imageBuf.bindMemory(to: UInt8.self).baseAddress,
                            imageData.count,
                            trustBuf.bindMemory(to: UInt8.self).baseAddress,
                            trustData.count,
                            manifestBuf.bindMemory(to: UInt8.self).baseAddress,
                            manifestData.count,
                            nil,
                            uniqueChipID
                        )
                    }
                }
            }
            try check(err, "挂载 Personalized DDI 失败")
            NSLog("[SideRemoteInstaller] ✅ Personalized DDI 挂载成功 (UniqueChipID=0x%llx)", uniqueChipID)
        }
    }

    private func queryUniqueChipIDLocked(adapter: OpaquePointer, handshake: OpaquePointer) throws -> UInt64 {
        guard let connectFn = SideFFI.lockdowndConnectRsd,
              let getValueFn = SideFFI.lockdowndGetValue,
              let freeFn = SideFFI.lockdowndClientFree,
              let getUintFn = SideFFI.plistGetUintVal else {
            throw fail("当前 IDevice 框架缺少 lockdownd 查询符号")
        }
        var client: OpaquePointer?
        try check(connectFn(adapter, handshake, &client), "连接 lockdownd (RSD) 失败")
        guard let client else { throw fail("lockdownd 客户端句柄为空") }
        defer { freeFn(client) }

        var value: plist_t?
        let getErr = "UniqueChipID".withCString { keyPtr in
            getValueFn(client, keyPtr, nil, &value)
        }
        try check(getErr, "读取设备 UniqueChipID 失败")
        guard let value else { throw fail("设备未返回 UniqueChipID") }
        defer { SideFFI.plistFree(value) }

        var chipID: UInt64 = 0
        getUintFn(value, &chipID)
        guard chipID != 0 else { throw fail("设备 UniqueChipID 无效") }
        return chipID
    }

    // MARK: - 统一连接接口 (带 Single-Flight 并发合并互斥锁与防风暴冷却)
    public func ensureConnected(pairing: PairingFile, targetIP: String = "10.7.0.1") throws {
        var lastErr: Error? = nil
        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            do {
                try ensureConnectedInternal(pairing: pairing, targetIP: targetIP)
                return
            } catch {
                lastErr = error
                if self.isInvalidHostIDError(error) {
                    if !pairing.hasRemotePairingCredentials {
                        self.flagPairingCredentialRejected()
                    }
                    throw error
                }
                if let ffi = error as? FFIError, ffi.isConnectionResetOrVPNInterference, !LoopbackVPNManager.shared.is10_7_LoopbackActive {
                    NSLog("[SideRemoteInstaller] 🛑 连接被重置且未开启回环 VPN，终止无效重试")
                    throw ffi
                }
                if let ffi = error as? FFIError, ffi.isPairVerifyExpiredOrMismatched {
                    NSLog("[SideRemoteInstaller] 🛑 系统明确挂断 pair-verify (early eof)，配对凭证在系统端已失效，终止盲目重试")
                    throw ffi
                }
                if let ffi = error as? FFIError, ffi.isInvalidService {
                    NSLog("[SideRemoteInstaller] ⚡️ 系统返回 InvalidService（当前 iOS 版本未开放该隧道服务），立即终止盲目重试并降级至兼容通道")
                    throw ffi
                }
                if attempt < maxAttempts {
                    NSLog("[SideRemoteInstaller] ⚠️ 第 %d/%d 次连接尝试未成功 (%@)，指数退避自愈重试...", attempt, maxAttempts, error.localizedDescription)
                    let sleepNs = UInt64(attempt) * 120_000_000
                    usleep(useconds_t(sleepNs / 1000))
                }
            }
        }
        if let err = lastErr {
            throw err
        }
    }

    private func ensureConnectedInternal(pairing: PairingFile, targetIP: String = "10.7.0.1") throws {
        guard pairing.hasValidCredentials else {
            throw fail("配对凭证缺少有效的 RemotePairing 或 Lockdown 密钥，请重新导入配对文件或重新配对")
        }
        connectionLock.lock()
        defer { connectionLock.unlock() }
        
        if isConnected {
            let matchingPairing = (lastConnectedPairingUDID == nil || lastConnectedPairingUDID == pairing.udid)
            if matchingPairing && !isTunnelEndpointStale(ip: connectedDeviceIP, heartbeat: heartbeat, timeoutSeconds: 0.15) {
                return
            }
            if matchingPairing {
                NSLog("[SideRemoteInstaller] 🔄 复用前检测到旧隧道已失效 (%@)，自动断开重建", connectedDeviceIP ?? "未知")
            }
            disconnect()
        }
        
        // 防并发风暴冷却：若同一配对文件在 1.5 秒内刚刚完整扫描失败过，直接复用错误避免启动双线程重复盲扫
        if let failTime = lastConnectFailTime,
           Date().timeIntervalSince(failTime) < 1.5,
           lastConnectedPairingUDID == pairing.udid,
           let prevErr = lastConnectFailError {
            throw prevErr
        }
        
        // 准备隔离的临时配对文件（使用 Application Support + 进程/UUID 唯一文件名，避免与 tmp/ 清理或并发实例冲突）
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let tmpDir = baseDir.appendingPathComponent("SideRemoteInstaller", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let uniqueName = "pf_\(getpid())_\(UUID().uuidString.prefix(8)).plist"
        let pairingURL = tmpDir.appendingPathComponent(uniqueName)
        let pairingPath = pairingURL.path
        
        // 提取或重组 XML Plist
        var plistDict: [String: Any] = [:]
        if let raw = pairing.rawData,
           let parsed = (try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil)) as? [String: Any] {
            plistDict = parsed
        } else {
            if let irk = pairing.altIRKData { plistDict["alt_irk"] = irk }
            if let rIdent = pairing.remoteIdentifier ?? pairing.hostID { plistDict["identifier"] = rIdent }
            if let pub = pairing.ed25519PublicKeyData { plistDict["public_key"] = pub }
            if let priv = pairing.ed25519PrivateKeyData { plistDict["private_key"] = priv }
            if let hc = pairing.hostCertificateData { plistDict["HostCertificate"] = hc }
            if let hk = pairing.hostPrivateKeyData { plistDict["HostPrivateKey"] = hk }
            if let dc = pairing.deviceCertificateData { plistDict["DeviceCertificate"] = dc }
            if let rc = pairing.rootCertificateData { plistDict["RootCertificate"] = rc }
            if let buid = pairing.systemBUID { plistDict["SystemBUID"] = buid }
            if let hid = pairing.hostID { plistDict["HostID"] = hid }
        }
        
        let data = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try data.write(to: pairingURL, options: [.atomic])
        // 第 0 批 hotd0g：临时配对 plist 用后即删
        defer { try? FileManager.default.removeItem(at: pairingURL) }
        let ensurePairingFilePresent: () -> Void = {
            if !FileManager.default.fileExists(atPath: pairingPath) {
                try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
                try? data.write(to: pairingURL, options: [.atomic])
            }
        }
        
        let hasRemote = plistDict["alt_irk"] != nil || plistDict["private_key"] != nil
        let hasLockdown = plistDict["HostCertificate"] != nil && plistDict["HostPrivateKey"] != nil
        let pairingExists = FileManager.default.fileExists(atPath: pairingPath)
        let identStr = (plistDict["identifier"] as? String) ?? "无"
        let pubKeyB64 = (plistDict["public_key"] as? Data)?.base64EncodedString() ?? "无"
        NSLog("[SideRemoteInstaller] 🔑 当前配对文件详情: identifier=%@, public_key=%@", identStr, pubKeyB64)
        
        // 收集候选连接目标 IP 地址 (全面兼容 LocalDevVPN、小火箭/Loon/Stash 代理以及软路由 10.7.0.1 回环反弹)
        var candidateIPs: [String] = []
        
        let isNoWiFi = CellularNetworkChecker.shared.isNoWiFi
        let isVPNActive = LoopbackVPNManager.shared.is10_7_LoopbackActive
        if isNoWiFi {
            NSLog("[SideRemoteInstaller] 📱 识别到当前未连接 Wi-Fi (纯蜂窝移动环境)，自动启用免 Wi-Fi 蜂窝直通通道")
        }
        
        // 1. 优先加入明确指定的目标 IP
        if !targetIP.isEmpty && !candidateIPs.contains(targetIP) {
            candidateIPs.append(targetIP)
        }
        
        let utunInfo = LoopbackVPNManager.shared.getActiveUtunInfo()
        
        // 2. 始终加入 10.7.0.1 标准回环地址 (支持 WireGuard 本地虚拟网卡与软路由 NAT 反弹；因有下方 isHostPortReachable 毫秒级非阻塞预检，绝不阻塞界面)
        // 在免 Wi-Fi 蜂窝网络或已开启标准回环 VPN 模式下将其置于首位，确保直连 TUN 网卡
        if isNoWiFi || (isVPNActive && utunInfo.ipAddress?.hasPrefix("10.7.") == true) {
            if !candidateIPs.contains("10.7.0.1") {
                candidateIPs.insert("10.7.0.1", at: 0)
            }
        } else {
            if !candidateIPs.contains("10.7.0.1") {
                candidateIPs.append("10.7.0.1")
            }
        }
        
        // 3. 若检测到小火箭、Loon、Stash 等代理分配的 utun 虚拟网卡 IP，加入其自身 IP 与网段网关
        // 注意：仅当 utun 是标准 10.7.0.* 回环网段时网关才是本机；其它第三方代理网段网关是远端服务器，不能置顶以防 ConnectionReset
        if let uip = utunInfo.ipAddress {
            let parts = uip.split(separator: ".")
            if parts.count == 4 {
                let gateway = "\(parts[0]).\(parts[1]).\(parts[2]).1"
                if uip.hasPrefix("10.7.0.") {
                    if !candidateIPs.contains(gateway) { candidateIPs.insert(gateway, at: 0) }
                    if !candidateIPs.contains(uip) { candidateIPs.insert(uip, at: 1) }
                } else {
                    if !candidateIPs.contains(uip) { candidateIPs.append(uip) }
                    if !candidateIPs.contains(gateway) { candidateIPs.append(gateway) }
                }
            }
        }
        
        // 4. 加入本地局域网候选 IP (仅在连接 Wi-Fi 时加入局域网 IP；纯蜂窝模式下严禁加入，避免向无效内网发起超时等待)
        if !isNoWiFi {
            for host in getTunnelHostCandidates() {
                if !candidateIPs.contains(host) {
                    candidateIPs.append(host)
                }
            }
        }
        if !candidateIPs.contains("127.0.0.1") {
            candidateIPs.append("127.0.0.1")
        }
        
        // 收集候选 RemotePairing 端口列表（非 49152 的真实动态端口始终优先于默认 49152；Bonjour 阻塞等待下移至 Step 1 RemotePairing 分支）
        var candidatePorts: [UInt16] = RemotePairingPortDiscoverer.shared.candidatePorts
        if !candidatePorts.contains(Self.rsdPort) {
            candidatePorts.append(Self.rsdPort)
        }
        
        // 若处于 Wi-Fi 环境，补充常规候选高端口
        if !isNoWiFi {
            for fallback in [49153, 49154, 49155] {
                let p = UInt16(fallback)
                if !candidatePorts.contains(p) {
                    candidatePorts.append(p)
                }
            }
        }
        
        emitDiag("ensureConnected pairingPath=\(pairingPath) exists=\(pairingExists) bytes=\(data.count) hasLockdown=\(hasLockdown) hasRemote=\(hasRemote) isNoWiFi=\(isNoWiFi) candidates=\(candidateIPs.joined(separator: ","))")
        NSLog("[SideRemoteInstaller] 正在连接设备，候选 IP 列表: %@, 候选端口: %@, 模式: %@, 凭证模式: (Remote: %@, Lockdown: %@)",
              candidateIPs.joined(separator: ", "),
              candidatePorts.map { String($0) }.joined(separator: ", "),
              isNoWiFi ? "免Wi-Fi蜂窝直通" : "标准局域网",
              hasRemote ? "有" : "无", hasLockdown ? "有" : "无")
        
        var lastErr: Error? = nil
        let checkTimeout = isNoWiFi ? 0.15 : 0.35
        var remoteInvalidHostID = isRemoteRejected(for: pairing)
        var lockdownInvalidHostID = isLockdownRejected(for: pairing)

        // 0. 最高优先级：免 VPN 本机直连（AF_INET6 ::ffff:<en0/bridge100>:62078 -> CoreDeviceProxy）
        if hasLockdown && !lockdownInvalidHostID {
            let directCandidates = NetworkInterface.directLockdownCandidates()
            emitDiag("step0 directCandidates=\(directCandidates.map { "\($0.name)=\($0.address)" }.joined(separator: ","))")
            for entry in directCandidates {
                let mappedIP = "::ffff:\(entry.address)"
                let reachable = LoopbackVPNManager.isHostPortReachable(host: mappedIP, ports: [Int(Self.lockdownPort)], timeoutSeconds: 0.25)
                emitDiag("step0 probe \(entry.name) [\(mappedIP)]:62078 reachable=\(reachable)")
                guard reachable else {
                    continue
                }
                do {
                    ensurePairingFilePresent()
                    emitDiag("step0 connectCoreDeviceProxy \(entry.name) [\(mappedIP)]:62078")
                    try connectCoreDeviceProxy(deviceIP: mappedIP, pairingFilePath: pairingPath, hostname: "Gnoix")
                    self.lastConnectedPairingUDID = pairing.udid
                    self.lastConnectFailTime = nil
                    self.lastConnectFailError = nil
                    emitDiag("step0 OK \(entry.name) [\(mappedIP)]")
                    return
                } catch {
                    lastErr = error
                    emitDiag("step0 FAIL \(entry.name) [\(mappedIP)] (existsAfter=\(FileManager.default.fileExists(atPath: pairingPath))): \(error.localizedDescription)")
                    if self.isInvalidHostIDError(error) {
                        lockdownInvalidHostID = true
                        self.flagLockdownCredentialRejected(pairing: pairing)
                        if !hasRemote {
                            throw error
                        }
                        NSLog("[SideRemoteInstaller] Classic 配对记录已被设备清除，继续尝试可用的 RemotePairing 凭证")
                        break
                    }
                    if let ffi = error as? FFIError, ffi.isInvalidService {
                        break
                    }
                }
            }
        }

        // 1. 优先尝试 iOS 17+ RemotePairing 隧道路由
        if hasRemote && !remoteInvalidHostID {
            if !isNoWiFi && RemotePairingPortDiscoverer.shared.allDiscoveredPorts.isEmpty {
                RemotePairingPortDiscoverer.shared.waitForDiscoveryIfNeeded(timeout: 1.0)
                for p in RemotePairingPortDiscoverer.shared.allDiscoveredPorts where p > 0 && !candidatePorts.contains(p) {
                    candidatePorts.insert(p, at: 0)
                }
                if let disc = RemotePairingPortDiscoverer.shared.discoveredPort, disc > 0 && !candidatePorts.contains(disc) {
                    candidatePorts.insert(disc, at: 0)
                }
            }
            var triedPorts = Set<UInt16>()
            var stopRemoteForLockdownFallback = false
            for ip in candidateIPs {
                if stopRemoteForLockdownFallback { break }
                for port in candidatePorts {
                    if stopRemoteForLockdownFallback { break }
                    triedPorts.insert(port)
                    // 毫秒级预检：若端口无响应则秒级跳过，杜绝进入 C/Rust 层触发 75 秒套接字超时导致界面卡死
                    guard LoopbackVPNManager.isHostPortReachable(host: ip, ports: [Int(port)], timeoutSeconds: checkTimeout) else {
                        continue
                    }
                    do {
                        ensurePairingFilePresent()
                        emitDiag("step1 connectRemotePairing \(ip):\(port)")
                        try connectRemotePairing(deviceIP: ip, pairingFilePath: pairingPath, hostname: "Gnoix", port: port, extraHosts: candidateIPs)
                        RemotePairingPortDiscoverer.shared.recordDiscoveredPort(port)
                        if isNoWiFi {
                            NSLog("[SideRemoteInstaller] 🎉 免 Wi-Fi 蜂窝直连通道握手成功！(IP: %@:%d)", ip, port)
                        }
                        self.lastConnectedPairingUDID = pairing.udid
                        self.lastConnectFailTime = nil
                        self.lastConnectFailError = nil
                        emitDiag("step1 OK \(ip):\(port)")
                        return
                    } catch {
                        lastErr = error
                        emitDiag("step1 FAIL \(ip):\(port): \(error.localizedDescription)")
                        if self.isInvalidHostIDError(error) {
                            remoteInvalidHostID = true
                            self.flagRemoteCredentialRejected(pairing: pairing)
                            if hasLockdown && !lockdownInvalidHostID {
                                NSLog("[SideRemoteInstaller] ⚠️ RemotePairing 凭证被拒 (InvalidHostID)，回退同一文件中的 Classic Lockdown 凭证")
                                stopRemoteForLockdownFallback = true
                                break
                            }
                            throw error
                        }
                        if let ffi = error as? FFIError, (ffi.isPairVerifyExpiredOrMismatched || ffi.isConnectionResetOrVPNInterference) {
                            // 若为双协议文件且 Lockdown 半边已报 InvalidHostID，记录精准双协议提示但不截断其它候选端口（如 59981）
                            if lockdownInvalidHostID && !remoteInvalidHostID {
                                lastErr = fail("免 VPN 配对已失效 (InvalidHostID)。请用 GnoixPair 重新配对，或开启 10.7.0.1 回环 VPN 后重试。")
                            }
                            continue
                        }
                    }
                }
            }
            
            // 1.5 核心自愈：仅当 Bonjour 完全未发现任何可用端口时，才尝试本地动态端口盲扫自愈；
            // Wi‑Fi 环境下扫描全部候选 IP；5G 断网窗口下仅当 10.7.0.1:62078 已打通时才扫 10.7.0.1，
            // 解决重启后动态 RSD 端口漂移导致断网/快捷指令第二步连接失败的问题。
            let canScanInOfflineGlitchWindow = isNoWiFi
                && (utunInfo.ipAddress?.hasPrefix("10.7.") == true)
                && candidateIPs.contains("10.7.0.1")
                && LoopbackVPNManager.isHostPortReachable(host: "10.7.0.1", ports: [62078], timeoutSeconds: 0.25)
            if !stopRemoteForLockdownFallback
                && (!isNoWiFi || canScanInOfflineGlitchWindow)
                && RemotePairingPortDiscoverer.shared.allDiscoveredPorts.isEmpty {
                let scanHosts = isNoWiFi
                    ? ["10.7.0.1"]
                    : candidateIPs.filter { $0 != "127.0.0.1" }
                for ip in scanHosts {
                    if stopRemoteForLockdownFallback { break }
                    let scannedPorts = scanLocalDynamicRemotePairingPorts(on: ip, excluding: triedPorts, maxResults: 5)
                    for port in scannedPorts {
                        if stopRemoteForLockdownFallback { break }
                        triedPorts.insert(port)
                        do {
                            NSLog("[SideRemoteInstaller] ⚡️ 尝试通过自愈扫描到的动态 RemotePairing 端口连接: %@:%d", ip, port)
                            try connectRemotePairing(deviceIP: ip, pairingFilePath: pairingPath, hostname: "Gnoix", port: port, extraHosts: candidateIPs)
                            RemotePairingPortDiscoverer.shared.recordDiscoveredPort(port)
                            self.lastConnectedPairingUDID = pairing.udid
                            self.lastConnectFailTime = nil
                            self.lastConnectFailError = nil
                            return
                        } catch {
                            lastErr = error
                            NSLog("[SideRemoteInstaller] IP: %@:%d 的动态端口 RemotePairing 连接未成功: %@", ip, port, error.localizedDescription)
                            if self.isInvalidHostIDError(error) {
                                remoteInvalidHostID = true
                                self.flagRemoteCredentialRejected(pairing: pairing)
                                if hasLockdown && !lockdownInvalidHostID {
                                    NSLog("[SideRemoteInstaller] ⚠️ RemotePairing 动态端口亦被拒 (InvalidHostID)，回退同一文件中的 Lockdown 凭证")
                                    stopRemoteForLockdownFallback = true
                                    break
                                }
                                throw error
                            }
                        }
                    }
                }
            }
            if !isNoWiFi {
                RemotePairingPortDiscoverer.shared.invalidateAndRefresh()
            }
        }
        
        // 2. 备用尝试 CoreDeviceProxy (Lockdown) 路由
        if hasLockdown && !lockdownInvalidHostID {
            for ip in candidateIPs {
                // 若该 IP 连不上 62078 则秒级跳过，避免长时间阻塞
                guard LoopbackVPNManager.isHostPortReachable(host: ip, ports: [62078], timeoutSeconds: 0.3) else {
                    continue
                }
                do {
                    ensurePairingFilePresent()
                    emitDiag("step2 connectCoreDeviceProxy \(ip)")
                    try connectCoreDeviceProxy(deviceIP: ip, pairingFilePath: pairingPath, hostname: "Gnoix")
                    self.lastConnectedPairingUDID = pairing.udid
                    self.lastConnectFailTime = nil
                    self.lastConnectFailError = nil
                    emitDiag("step2 OK \(ip)")
                    return
                } catch {
                    if lastErr == nil {
                        lastErr = error
                    }
                    emitDiag("step2 FAIL \(ip): \(error.localizedDescription)")
                    if self.isInvalidHostIDError(error) {
                        lockdownInvalidHostID = true
                        self.flagLockdownCredentialRejected(pairing: pairing)
                        if !hasRemote {
                            throw error
                        }
                        NSLog("[SideRemoteInstaller] ⚠️ Lockdown 凭证亦被拒 (InvalidHostID)，继续检查是否还有其它可用路由")
                        break
                    }
                    if let ffi = error as? FFIError, ffi.isInvalidService {
                        break
                    }
                }
            }
        }
        
        let finalError: Error
        if lockdownInvalidHostID && hasRemote && !remoteInvalidHostID {
            finalError = fail("免 VPN 配对已失效 (InvalidHostID)。请用 GnoixPair 重新配对，或开启 10.7.0.1 回环 VPN 后重试。")
        } else if remoteInvalidHostID && hasLockdown && !lockdownInvalidHostID {
            finalError = fail("回环配对已失效 (InvalidHostID)。请连 Wi-Fi/热点走免 VPN 直连，或重新配对。")
        } else if hasRemote && !hasLockdown && !LoopbackVPNManager.shared.has10_7LoopbackOnly && LoopbackVPNManager.shared.hasDirectLockdownChannel {
            finalError = fail("仅含回环配对凭证：请开启 10.7.0.1 回环 VPN，或再导入 Lockdown 配对文件走免 VPN。")
        } else {
            finalError = lastErr ?? fail("配对凭证缺少有效密钥，或无法连接设备。")
        }
        let allProtocolsRejected = (remoteInvalidHostID || !hasRemote) && (lockdownInvalidHostID || !hasLockdown) && (remoteInvalidHostID || lockdownInvalidHostID)
        if allProtocolsRejected || (isInvalidHostIDError(finalError) && !hasRemote) {
            flagPairingCredentialRejected()
        }
        self.lastConnectedPairingUDID = pairing.udid
        self.lastConnectFailTime = Date()
        self.lastConnectFailError = finalError
        throw finalError
    }
    
    // MARK: - AFC 暂存推送 (标准生产模式：解包 IPA 并推送 <AppName>.app 目录至 /PublicStaging/<AppName>.app)
    
    private struct BundleEntry {
        let relativePath: String
        let isDirectory: Bool
        let size: Int
    }

    private func bundleEntries(_ root: String) throws -> [BundleEntry] {
        let fm = FileManager.default
        guard let walker = fm.enumerator(atPath: root) else { throw fail("无法枚举目录: \(root)") }
        var entries: [BundleEntry] = []
        for case let relative as String in walker {
            let path = (root as NSString).appendingPathComponent(relative)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            // 直接读取属性，不解析软链接，避免外部链接或损坏链接引发异常
            let size = isDir.boolValue ? 0
                : ((try? fm.attributesOfItem(atPath: path)[.size]) as? Int) ?? 0
            entries.append(BundleEntry(relativePath: relative, isDirectory: isDir.boolValue, size: size))
        }
        return entries
    }


    private func makeDirectory(_ afc: OpaquePointer, _ path: String) throws {
        NSLog("[SideRemoteInstaller] [AFC] 正在创建目录: %@", path)
        let err = path.withCString { SideFFI.makeDirectory(afc, $0) }
        if let err = err {
            if let ffiErr = ffiError(err, "创建目录失败: \(path)") {
                // AFC_E_OBJECT_EXISTS = 8，如果目录已存在，记录并安全跳过
                if ffiErr.code == 8 || ffiErr.subCode == 8 || ffiErr.message.contains("ObjectExists") || ffiErr.message.contains("exists") {
                    NSLog("[SideRemoteInstaller] [AFC] 目录已存在，跳过: %@", path)
                    return
                }
                NSLog("[SideRemoteInstaller] [AFC] ⚠️ 创建目录返回错误: %@, %@", path, ffiErr.description)
                throw ffiErr
            }
        }
        NSLog("[SideRemoteInstaller] [AFC] 目录创建成功: %@", path)
    }

    private func uploadFile(_ afc: OpaquePointer, localPath: String, remotePath: String) throws -> Int {
        let fileURL = URL(fileURLWithPath: localPath)
        let localHandle = try FileHandle(forReadingFrom: fileURL)
        defer { try? localHandle.close() }
        
        var file: OpaquePointer?
        let openErr = remotePath.withCString { SideFFI.fileOpen(afc, $0, AfcWrOnly, &file) }
        try check(openErr, "afc_file_open 失败: \(remotePath)")
        guard let file else { throw fail("AFC 文件句柄为空: \(remotePath)") }
        defer { _ = SideFFI.fileClose(file) }

        let chunkSize = 256 * 1024
        var totalWritten = 0
        while true {
            var writeError: Error?
            var bytesRead = 0
            autoreleasepool {
                let chunkData = localHandle.readData(ofLength: chunkSize)
                bytesRead = chunkData.count
                if bytesRead > 0 {
                    chunkData.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        let err = SideFFI.fileWrite(file, base, bytesRead)
                        if let ffi = ffiError(err, "afc_file_write 写入失败: \(remotePath) (偏移: \(totalWritten), 大小: \(bytesRead))") {
                            writeError = ffi
                        }
                    }
                    totalWritten += bytesRead
                }
            }
            if let err = writeError { throw err }
            if bytesRead < chunkSize { break }
        }
        return totalWritten
    }

    private func uploadBundle(
        _ afc: OpaquePointer,
        bundlePath: String,
        remoteRoot: String,
        onProgress: ((Double) -> Void)? = nil
    ) throws {


        let entries = try bundleEntries(bundlePath)
        
        // 1. 预先建立根目录与所有子目录层级 (精细打点)
        NSLog("[SideRemoteInstaller] [AFC] mkdir root: %@", remoteRoot)
        try makeDirectory(afc, remoteRoot)
        NSLog("[SideRemoteInstaller] [AFC] mkdir root finished")
        
        let dirEntries = entries.filter { $0.isDirectory }.sorted {
            $0.relativePath.components(separatedBy: "/").count < $1.relativePath.components(separatedBy: "/").count
        }
        for entry in dirEntries {
            let dirPath = "\(remoteRoot)/\(entry.relativePath)"
            try makeDirectory(afc, dirPath)
        }
        NSLog("[SideRemoteInstaller] [AFC] 所有子目录创建完成，共 %d 个", dirEntries.count)
        
        let files = entries.filter { !$0.isDirectory }
        let totalBytes = files.reduce(0) { $0 + UInt64($1.size) }
        var uploadedBytes: UInt64 = 0
        var lastLogDate = Date()
        
        NSLog("[SideRemoteInstaller] [AFC] 开始推送文件，共 %d 个文件，总计 %llu 字节", files.count, totalBytes)
        
        for file in files {
            let localPath = (bundlePath as NSString).appendingPathComponent(file.relativePath)
            let remotePath = "\(remoteRoot)/\(file.relativePath)"
            
            let bytes = try uploadFile(afc, localPath: localPath, remotePath: remotePath)
            uploadedBytes += UInt64(bytes)
            
            let frac = min(1.0, Double(uploadedBytes) / Double(max(1, totalBytes)))
            onProgress?(frac)
            
            if Date().timeIntervalSince(lastLogDate) > 0.8 || uploadedBytes >= totalBytes {
                NSLog("[SideRemoteInstaller] [AFC] 推送进度: %.1f%% (%llu/%llu 字节, %@)",
                      frac * 100, uploadedBytes, totalBytes, file.relativePath)
                lastLogDate = Date()
            }
        }
        NSLog("[SideRemoteInstaller] [AFC] 所有文件推送完成！")
    }

    private final class ProgressBox {
        let callback: (String, Double) -> Void
        let startTime = Date()
        var maxProgress: UInt64 = 0
        var isCompleted: Bool = false
        init(callback: @escaping (String, Double) -> Void) {
            self.callback = callback
        }
    }

    // MARK: - 端内安装入口 (标准 iOS 官方 IPA 直装通道)
    public func installIPA(
        packageURL: URL,
        bundleID: String,
        pairingFile: PairingFile,
        onProgress: @escaping (String, Double) -> Void
    ) async throws {
        beginInstallOperation()
        defer { endInstallOperation() }
        onProgress("正在准备应用安装包...", 0.05)
        
        let fileManager = FileManager.default
        let finalIPAURL: URL
        var tempStagingIPA: URL? = nil
        
        if packageURL.pathExtension.lowercased() == "ipa" {
            finalIPAURL = packageURL
            NSLog("[SideRemoteInstaller] 直接使用标准 IPA 安装包: %@", finalIPAURL.path)
        } else {
            // 输入为 .app 散装目录，打包为标准规范的 Payload/*.app IPA 压缩包以保证 Unix 权限与软链接完整性
            NSLog("[SideRemoteInstaller] 检测到输入为 App 目录，正在打包为标准 IPA 安装包: %@", packageURL.path)
            onProgress("正在打包应用安装包...", 0.08)
            let tempDir = fileManager.temporaryDirectory.appendingPathComponent("gnoix_ipa_\(UUID().uuidString)")
            let payloadDir = tempDir.appendingPathComponent("Payload")
            try fileManager.createDirectory(at: payloadDir, withIntermediateDirectories: true)
            var appDirName = packageURL.lastPathComponent
            if let underscoreIdx = appDirName.firstIndex(of: "_"), appDirName.hasSuffix(".app") {
                let prefix = String(appDirName[..<underscoreIdx])
                if UUID(uuidString: prefix) != nil {
                    appDirName = String(appDirName[appDirName.index(after: underscoreIdx)...])
                }
            }
            let destApp = payloadDir.appendingPathComponent(appDirName)
            try fileManager.copyItem(at: packageURL, to: destApp)
            
            let tempIPA = fileManager.temporaryDirectory.appendingPathComponent("install_\(UUID().uuidString).ipa")
            try fileManager.zipItem(at: tempDir, to: tempIPA, shouldKeepParent: false)
            try? fileManager.removeItem(at: tempDir)
            
            finalIPAURL = tempIPA
            tempStagingIPA = tempIPA
        }
        defer {
            if let tmp = tempStagingIPA {
                try? fileManager.removeItem(at: tmp)
            }
        }
        
        AutoSignManager.log(">>> [桌面安装] 目标应用 Bundle ID: \(bundleID)")
        
        // 3. 建立或复用持久 RSD 隧道与 AFC 传输通道；
        //    iOS 16 ~ 17.3.1（无 CoreDeviceProxy / RSD）或仅含传统 Lockdown 凭证时，
        //    直接使用基于 OpenSSL.framework 的原生 Lockdown 62078 引擎完成 AFC 上传与 installation_proxy 安装
        //    （彻底绕过 IDevice Lockdown-over-TCP 的 BrokenPipe/early eof 与苹果 CFStream 的 OSStatus -9807）。
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let isPre174 = (osVer.majorVersion < 17) || (osVer.majorVersion == 17 && osVer.minorVersion < 4)
        var afcHandle: OpaquePointer? = nil
        var lockdownProvider: OpaquePointer? = nil
        var useLockdownProvider = false
        defer {
            if let afcHandle {
                SideFFI.clientFree(afcHandle)
            }
            if let lockdownProvider {
                SideFFI.ideviceProviderFree(lockdownProvider)
            }
        }

        var rsdInvalidHostID = false

        // 0. 优先尝试原生 IDevice Lockdown 62078 内核 TCP 直连（afc_client_connect + installation_proxy_connect）：
        //    实测 ::ffff:<en0/bridge100>:62078 仅需毫秒级，彻底避免 20MB IPA 在 jktcp 用户态协议栈上超时卡死，
        //    也不与 TXMDebugger 的 CoreDeviceProxy RSD 隧道互相干扰。
        if pairingFile.hasLockdownCredentials,
           !isLockdownRejected(for: pairingFile),
           let afcLockdownFn = SideFFI.afcClientConnect,
           SideFFI.installationProxyConnect != nil {
            onProgress("正在连接原生 Lockdown 62078 通道...", 0.14)
            AutoSignManager.log(">>> [桌面安装] 优先尝试原生 IDevice Lockdown 62078 直连通道...")
            var candidateProvider: OpaquePointer? = nil
            do {
                let provider = try createLockdownProvider(pairing: pairingFile)
                candidateProvider = provider
                var lcAfc: OpaquePointer? = nil
                if let connErr = ffiError(afcLockdownFn(provider, &lcAfc), "Lockdown AFC 连接失败") {
                    throw connErr
                }
                guard let validAfc = lcAfc else {
                    throw fail("Lockdown AFC 句柄为空")
                }
                lockdownProvider = provider
                candidateProvider = nil
                afcHandle = validAfc
                useLockdownProvider = true
                AutoSignManager.log(">>> [桌面安装] ✅ 原生 Lockdown 62078 AFC 传输通道已就绪")
                NSLog("[SideRemoteInstaller] ✅ 原生 Lockdown 62078 AFC 客户端连接成功！")
            } catch {
                if let candidateProvider {
                    SideFFI.ideviceProviderFree(candidateProvider)
                }
                if isInvalidHostIDError(error) {
                    flagLockdownCredentialRejected(pairing: pairingFile)
                    if !pairingFile.hasRemotePairingCredentials {
                        throw error
                    }
                    NSLog("[SideRemoteInstaller] ⚠️ 原生 Lockdown 62078 凭证被拒 (InvalidHostID)，回退 RemotePairing RSD 隧道")
                    AutoSignManager.log(">>> [桌面安装] 免 VPN 配对已失效，回退回环 RSD 通道...")
                } else {
                    NSLog("[SideRemoteInstaller] 原生 Lockdown 62078 AFC 未就绪 (%@)，回退 RSD / OpenSSL 通道...", error.localizedDescription)
                    AutoSignManager.log(">>> [桌面安装] 原生 Lockdown 62078 未就绪，回退 RSD 隧道...")
                }
            }
        }

        if afcHandle == nil {
            do {
                if isPre174 && pairingFile.hasLockdownCredentials {
                    throw fail("当前系统为 iOS \(osVer.majorVersion).\(osVer.minorVersion)，直接启用 OpenSSL Lockdown 62078 安装通道")
                }
                guard pairingFile.hasRemotePairingCredentials || pairingFile.hasLockdownCredentials else {
                    throw fail("配对文件缺少有效凭证，无法建立 RSD 隧道")
                }
                onProgress("正在连接 iOS 17 RSD 隧道 (CoreDeviceProxy / RemotePairing)...", 0.15)
                AutoSignManager.log(">>> [桌面安装] 正在建立或复用 RSD 隧道 (CoreDeviceProxy / RemotePairing)...")
                afcHandle = try await connectAfcWithPersistenceAndGlitchSupport(pairing: pairingFile, onProgress: onProgress)
                guard self.isConnected else {
                    throw fail("设备未连接")
                }
                AutoSignManager.log(">>> [桌面安装] ✅ RSD 隧道与 AFC 传输通道已就绪")
                NSLog("[SideRemoteInstaller] RSD AFC 客户端连接成功！")
            } catch let rsdError {
                if isInvalidHostIDError(rsdError) {
                    if !pairingFile.hasRemotePairingCredentials {
                        flagLockdownCredentialRejected(pairing: pairingFile)
                        throw rsdError
                    }
                    if !pairingFile.hasLockdownCredentials {
                        flagRemoteCredentialRejected(pairing: pairingFile)
                        throw rsdError
                    }
                    rsdInvalidHostID = true
                    if !isLockdownRejected(for: pairingFile) {
                        flagRemoteCredentialRejected(pairing: pairingFile)
                    }
                    NSLog("[SideRemoteInstaller] ⚠️ RemotePairing 凭证被拒 (InvalidHostID)，回退 OpenSSL Lockdown 62078 通道")
                    AutoSignManager.log(">>> [桌面安装] 回环配对已失效，回退 Lockdown 通道...")
                }
                guard pairingFile.hasLockdownCredentials, !isLockdownRejected(for: pairingFile) else {
                    throw rsdError
                }
                NSLog("[SideRemoteInstaller] ⚡️ 切换至 OpenSSL 原生 Lockdown 62078 安装通道 (%@)...", rsdError.localizedDescription)
                AutoSignManager.log(">>> [桌面安装] 启用 OpenSSL 原生 Lockdown 62078 通道 (兼容 iOS 16 ~ 17.3.1)...")
                onProgress("正在连接 OpenSSL Lockdown 62078 通道...", 0.16)
                do {
                    try await LockdownInstallationClient.shared.installSignedApp(
                        packageURL: finalIPAURL,
                        bundleID: bundleID,
                        pairingFile: pairingFile
                    ) { state in
                        switch state {
                        case .discoveringEndpoint:
                            onProgress("正在探测本地 Lockdown 62078 通道...", 0.20)
                        case .connectingLockdown(let host):
                            onProgress("正在连接 Lockdown (\(host):62078)...", 0.24)
                        case .authenticating:
                            onProgress("正在进行 OpenSSL Lockdown 双向 TLS 认证...", 0.28)
                        case .uploadingPackage(let p):
                            onProgress("正在通过 AFC 上传安装包 (\(Int(p * 100))%)...", 0.30 + p * 0.40)
                        case .installing(let status, let p):
                            onProgress("系统安装中: \(status) (\(Int(p * 100))%)...", 0.70 + p * 0.30)
                        case .completed:
                            onProgress("安装完成", 1.0)
                        case .idle, .failed:
                            break
                        }
                    }
                    AutoSignManager.log(">>> [桌面安装] 🎉 已通过 OpenSSL Lockdown 62078 通道完成安装！")
                    return
                } catch let lockdownError {
                    NSLog("[SideRemoteInstaller] OpenSSL Lockdown 62078 安装失败: %@", lockdownError.localizedDescription)
                    if isInvalidHostIDError(lockdownError) {
                        // 单协议文件直接判失效；双协议文件仅当 RemotePairing 同样被设备明确拒绝时才判整份失效
                        if !pairingFile.hasRemotePairingCredentials || rsdInvalidHostID {
                            flagPairingCredentialRejected()
                        }
                        throw lockdownError
                    }
                    if isPre174 {
                        throw lockdownError
                    }
                    throw fail("\(rsdError.localizedDescription)\n（OpenSSL Lockdown 62078 降级亦未通过：\(lockdownError.localizedDescription)）")
                }
            }
        }
        guard let afc = afcHandle else {
            throw fail("AFC 传输通道未就绪")
        }
        
        let isHostApp = bundleID.caseInsensitiveCompare(Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix") == .orderedSame
        let isRSDTransport = !useLockdownProvider && self.adapter != nil && self.handshake != nil
        // 仅安装第三方应用时才为 RSD 通道启动后台音频保活，避免 Gnoix 自己在后台被挂起而中断状态回读。
        // 宿主自更新严禁保活：旧宿主进程只要继续停留在后台运行，SpringBoard/installation_proxy 就无法
        // 立即终止旧实例并完成覆盖安装，iPad RSD 上会表现为几分钟毫无反应/安装不结束。
        var didStartRSDKeepAlive = false
        if isRSDTransport && !isHostApp {
            InstallKeepAlive.shared.start()
            didStartRSDKeepAlive = true
            NSLog("[SideRemoteInstaller] 🔊 RSD 安装第三方应用，启动后台音频保活")
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        defer {
            if didStartRSDKeepAlive {
                InstallKeepAlive.shared.stop()
            }
        }
        
        // 确保 PublicStaging 目录存在 (注意：AFC jail 相对路径绝无前导斜杠)
        // 使用固定文件名覆盖写入，避免多次安装/续签在 /PublicStaging 持续堆积 50MB+ 历史临时包
        let stagingDir = "PublicStaging"
        try? makeDirectory(afc, stagingDir)
        let remoteIPAFileName = "\(stagingDir)/gnoix_staging.ipa"
        
        NSLog("[SideRemoteInstaller] 🚀 开始向设备暂存区流式高速推送完整 IPA: %@", remoteIPAFileName)
        AutoSignManager.log(">>> [桌面安装] 正在向设备暂存区流式推送安装包: \(remoteIPAFileName)")
        
        let fileAttrs = try? fileManager.attributesOfItem(atPath: finalIPAURL.path)
        let totalBytes = (fileAttrs?[.size] as? Int) ?? 0
        guard totalBytes > 0 else {
            throw fail("待安装的 IPA 文件为空或不可读: \(finalIPAURL.lastPathComponent)")
        }
        let localFileHandle = try FileHandle(forReadingFrom: finalIPAURL)
        defer { try? localFileHandle.close() }
        
        var remoteFileHandle: OpaquePointer?
        let openErr = remoteIPAFileName.withCString { SideFFI.fileOpen(afc, $0, AfcWrOnly, &remoteFileHandle) }
        try check(openErr, "afc_file_open 失败: \(remoteIPAFileName)")
        guard let remoteFileHandle else { throw fail("AFC 文件句柄为空: \(remoteIPAFileName)") }
        var remoteClosed = false
        defer {
            if !remoteClosed {
                _ = SideFFI.fileClose(remoteFileHandle)
            }
        }
        
        let chunkSize = 256 * 1024
        var offset = 0
        while true {
            var writeError: Error?
            var bytesRead = 0
            autoreleasepool {
                let chunkData = localFileHandle.readData(ofLength: chunkSize)
                bytesRead = chunkData.count
                if bytesRead > 0 {
                    chunkData.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        let writeErr = SideFFI.fileWrite(remoteFileHandle, base, bytesRead)
                        if let ffi = ffiError(writeErr, "afc_file_write 写入失败: \(remoteIPAFileName)") {
                            writeError = ffi
                        }
                    }
                    offset += bytesRead
                    let frac = min(1.0, Double(offset) / Double(max(1, totalBytes)))
                    let currentP = 0.20 + frac * 0.55
                    onProgress("正在向设备写入安装包 (\(Int(frac * 100))%)...", currentP)
                }
            }
            if let err = writeError { throw err }
            if bytesRead < chunkSize { break }
        }
        
        // 显式关闭远端文件并校验写入字节数，确保传输未截断后再触发 installd
        let closeErr = SideFFI.fileClose(remoteFileHandle)
        remoteClosed = true
        try check(closeErr, "afc_file_close 失败: \(remoteIPAFileName)")
        
        guard offset == totalBytes else {
            throw fail("IPA 推送字节数校验失败：本地 \(totalBytes) 字节，实际写入 \(offset) 字节，已中止安装以防损坏")
        }
        
        let mbText = String(format: "%.1f MB", Double(offset) / (1024.0 * 1024.0))
        NSLog("[SideRemoteInstaller] IPA 包推送并校验完成 (大小: %ld 字节 / %@)，就绪于: %@", offset, mbText, remoteIPAFileName)
        AutoSignManager.log(">>> [桌面安装] ✅ IPA 安装包推送并校验完成 (\(mbText), \(offset) 字节)")
        
        // 5. 调用 installation_proxy 完成桌面安装 (按 SideStore / idevice 规范传 nil，底层自动采用标准 Developer ClientOptions)
        onProgress("正在调用系统服务完成桌面安装...", 0.80)
        AutoSignManager.log(">>> [桌面安装] 正在调用系统 installation_proxy 服务写入桌面...")
        
        if isHostApp {
            NSLog("[SideRemoteInstaller] 💡 检测到目标为宿主应用自身 (Gnoix)，启用自刷新交接保护机制...")
            AutoSignManager.log(">>> [桌面安装] 💡 检测到目标为宿主应用自身 (Gnoix)")
            AutoSignManager.log(">>> [桌面安装] ℹ️ iOS installd 正在物理覆盖写入桌面。系统将在写入后自动退出前台应用，此为正常更新交接机制，退回桌面后重新点击图标即可生效！")
            
            UserDefaults.standard.set(true, forKey: "Gnoix_HostResignCompletedPendingRestart")
            UserDefaults.standard.synchronize()
        }
        
        // 非宿主应用安装：申请后台执行任务以便接收进度并完成收尾。
        // 宿主自更新：绝不能继续持有后台任务/音频保活，否则旧进程停留在后台会阻塞系统终止旧实例并覆盖安装；
        // 退回桌面后让系统立即挂起旧进程，SpringBoard 即可马上完成覆盖安装。
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        if !isHostApp {
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "SideAppInstallation") {
                NSLog("[SideRemoteInstaller] ⚠️ 安装后台任务已到期")
                if bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTask)
                    bgTask = .invalid
                }
            }
        }
        defer {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
        }
        
        let contextBox = ProgressBox(callback: onProgress)
        let contextPtr = Unmanaged.passRetained(contextBox).toOpaque()
        defer {
            Unmanaged<ProgressBox>.fromOpaque(contextPtr).release()
        }
        
        connectionLock.lock()
        let rsdAdapter = self.adapter
        let rsdHandshake = self.handshake
        connectionLock.unlock()
        let capturedLockdownProvider = lockdownProvider
        let capturedUseLockdown = useLockdownProvider
        let installErr: UnsafeMutablePointer<IdeviceFfiError>? = await withCheckedContinuation { continuation in
            let ipaPath = remoteIPAFileName
            DispatchQueue.global(qos: .userInitiated).async {
                NSLog("[SideRemoteInstaller] 正在专用后台线程连接 installation_proxy (Lockdown模式=%d)...", capturedUseLockdown ? 1 : 0)
                var ip: OpaquePointer?
                let connErr: UnsafeMutablePointer<IdeviceFfiError>?
                if capturedUseLockdown {
                    if let provider = capturedLockdownProvider, let connectFn = SideFFI.installationProxyConnect {
                        connErr = connectFn(provider, &ip)
                    } else {
                        continuation.resume(returning: nil)
                        return
                    }
                } else {
                    guard let adapter = rsdAdapter, let handshake = rsdHandshake else {
                        continuation.resume(returning: nil)
                        return
                    }
                    connErr = SideFFI.installationProxyConnectRsd(adapter, handshake, &ip)
                }
                if let connErr = connErr {
                    continuation.resume(returning: connErr)
                    return
                }
                guard let ip = ip else {
                    continuation.resume(returning: nil)
                    return
                }
                defer { _ = SideFFI.installationProxyClientFree(ip) }
                
                NSLog("[SideRemoteInstaller] installation_proxy 连接成功，发送安装请求: %@", ipaPath)
                
                // 宿主自身更新必须尽快退后台释放前台锁；非宿主安装若 2.2s 无任何进度回调也自动兜底退后台
                GnoixInstallBackgroundHelper.scheduleAutoBackground(
                    isHostApp: isHostApp,
                    monitorStall: true,
                    progressProvider: { contextBox.maxProgress }
                )
                
                // RSD 长等待心跳日志：用于确认进程在后台是否仍保持活跃以及 installation_proxy 是否收到进度回调
                let waitTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                waitTimer.schedule(deadline: .now() + 3, repeating: 3)
                waitTimer.setEventHandler {
                    let elapsed = String(format: "%.1f", Date().timeIntervalSince(contextBox.startTime))
                    NSLog("[SideRemoteInstaller] installation_proxy 等待中 elapsed=%@s maxProgress=%llu%% (host=%@)", elapsed, contextBox.maxProgress, isHostApp ? "yes" : "no")
                }
                waitTimer.resume()
                defer { waitTimer.cancel() }
                
                // 关键修正：options 必须传递 nil！若传递非空外部 plist 指针将触发 Rust 底层 Tag 解引用 panic
                let requestStart = Date()
                NSLog("[SideRemoteInstaller] 已提交 installation_proxy 安装请求，开始等待系统安装回调: %@", ipaPath)
                let err = ipaPath.withCString { p in
                    SideFFI.installationProxyInstallWithCallback(ip, p, nil, { progress, ctx in
                        guard let ctx = ctx else { return }
                        let box = Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue()
                        let elapsed = String(format: "%.2f", Date().timeIntervalSince(box.startTime))
                        NSLog("[SideRemoteInstaller] installation_proxy 回调进度: %llu%% (+%@s)", progress, elapsed)
                        AutoSignManager.log(">>> [桌面安装] 系统安装进度: \(progress)% (+\(elapsed)s)")
                        box.maxProgress = max(box.maxProgress, progress)
                        if progress >= 100 {
                            box.isCompleted = true
                        }
                        let frac = 0.80 + (Double(progress) / 100.0) * 0.20
                        box.callback("正在安装至主屏幕 (\(progress)%)...", frac)
                    }, contextPtr)
                }
                let totalElapsed = String(format: "%.2f", Date().timeIntervalSince(requestStart))
                NSLog("[SideRemoteInstaller] installation_proxy 安装请求返回 (耗时 %@s, maxProgress=%llu%%, err=%@)", totalElapsed, contextBox.maxProgress, err == nil ? "nil" : "non-nil")
                continuation.resume(returning: err)
            }
        }
        
        // 关键防护：如果 installation_proxy 报告进度已经达到 100% (或者 >= 70% 且返回的是 EOF/通道正常关闭)，
        // 则表示 iOS 系统的 installd 守护进程已经完成了主屏幕注册与桌面写入。
        if contextBox.isCompleted || contextBox.maxProgress >= 100 {
            NSLog("[SideRemoteInstaller] 🎉 installation_proxy 回调进度已达 100%%，应用已成功安装至主屏幕！")
            AutoSignManager.log(">>> [桌面安装] 🎉 installation_proxy 回调 100%，已成功写入桌面！")
        } else if let err = installErr {
            let ffi = ffiError(err, "桌面安装写入失败")
            let errMsg = (ffi?.message ?? "").lowercased()
            if contextBox.maxProgress >= 70 && (errMsg.contains("eof") || errMsg.contains("closed") || errMsg.contains("reset") || errMsg.contains("broken pipe")) {
                NSLog("[SideRemoteInstaller] 🎉 installation_proxy 进度已达 %llu%% 且收到连接结束信号 (%@)，应用已成功安装！", contextBox.maxProgress, errMsg)
                AutoSignManager.log(">>> [桌面安装] 🎉 进度已达 \(contextBox.maxProgress)%，通道正常关闭，已成功写入桌面！")
            } else {
                AutoSignManager.log(">>> [桌面安装] ❌ installation_proxy 报错: \(ffi?.description ?? "未知错误")")
                // 错误指针已经被 ffiError 消费并释放，绝不能再传给 check/ffiError，否则二次释放触发 SIGSEGV。
                if let ffi {
                    throw ffi
                }
                throw fail("桌面安装写入失败：未知错误")
            }
        }
        
        NSLog("[SideRemoteInstaller] 🎉 installation_proxy 安装调用成功！")
        AutoSignManager.log(">>> [桌面安装] 🎉 全部安装流程完成！")
        onProgress("🎉 安装成功！已成功写入主屏幕桌面！", 1.0)
        
        if isHostApp {
            AutoSignManager.log(">>> [桌面安装] 🎉 宿主重签覆盖写入完成！即将退出旧实例，请从设备桌面重新打开 Gnoix。")
            if didStartRSDKeepAlive {
                InstallKeepAlive.shared.stop()
            }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            exit(0)
        }
    }
    
    // MARK: - 通过 iOS 17+ 原生 RemotePairing RSD 隧道直接注入 7 天描述文件 (SideStore 官方方案，免重装应用/秒级生效)
    public func installProvisioningProfile(
        profileData: Data,
        pairing: PairingFile,
        skipWaitForNetworkRestore: Bool = false,
        allowInteractiveGlitchPrompt: Bool = true
    ) async throws {
        var lastError: Error? = nil
        let directLockdownAlreadyAvailable = pairing.hasLockdownCredentials && LoopbackVPNManager.shared.hasDirectLockdownChannel
        let isPureCellularNoDirect = CellularNetworkChecker.shared.isNoWiFi && !directLockdownAlreadyAvailable
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let isPre174 = (osVer.majorVersion < 17) || (osVer.majorVersion == 17 && osVer.minorVersion < 4)
        let shouldFastFailBeforeGlitch = allowInteractiveGlitchPrompt && isPureCellularNoDirect
        
        // 1. 常规快速尝试 (若处于 Wi-Fi，或本地 10.7.0.1 / WireGuard 隧道正处于活跃状态，毫秒级直接完成，绝不无故打扰用户)
        do {
            try performInstallProvisioningProfile(
                profileData: profileData,
                pairing: pairing,
                fastFailSingleAttempt: shouldFastFailBeforeGlitch
            )
            NSLog("[SideRemoteInstaller] 🎉 初次尝试直接注入成功！(本地通道活跃，无需断网)")
            return
        } catch {
            lastError = error
            disconnect()
            if isInvalidHostIDError(error) {
                NSLog("[SideRemoteInstaller] 🛑 检测到配对凭证失效 (InvalidHostID)，跳过断网弹窗")
                throw error
            }
            if !isPureCellularNoDirect, (error as? FFIError)?.isPairVerifyExpiredOrMismatched == true {
                NSLog("[SideRemoteInstaller] 🛑 非纯蜂窝环境下检测到配对校验失败，跳过断网弹窗")
                throw error
            }
            if let ffi = error as? FFIError, ffi.isInvalidService, (isPre174 || !isPureCellularNoDirect) {
                NSLog("[SideRemoteInstaller] ⚡️ 检测到系统不支持该远程隧道服务 (InvalidService)，跳过 VPN 回环与断网重试，秒级降级至兼容通道")
                throw ffi
            }
            NSLog("[SideRemoteInstaller] 初次常规注入未直接通过: %@，准备切换自愈方案...", error.localizedDescription)
        }
        
        // 1.1 关键自愈：非纯蜂窝交互弹窗场景下，若当前检测到本地 VPN (10.7.0.1 / utun) 已处于活跃状态，
        // 初次失败通常是由于「先开 Gnoix 后开 VPN」导致的旧 Socket 重置，断开后立即使用 VPN 新通道快速重试一次！
        // 纯 5G 且允许弹断网窗时直接进入 Step 2，避免重复撞 5G 10.7.0.1 失败。
        let isVPNActive = LoopbackVPNManager.shared.is10_7_LoopbackActive
        if isVPNActive && !shouldFastFailBeforeGlitch {
            NSLog("[SideRemoteInstaller] ⚡️ 检测到本地 VPN 回环通道已激活，正在使用重置后的新通道极速重试注入...")
            try? await Task.sleep(nanoseconds: 300_000_000)
            do {
                try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
                NSLog("[SideRemoteInstaller] 🎉 VPN 回环通道重试直接注入成功！")
                return
            } catch {
                lastError = error
                NSLog("[SideRemoteInstaller] VPN 回环通道重试未通过: %@", error.localizedDescription)
                disconnect()
                if isInvalidHostIDError(error) {
                    throw error
                }
                if !isPureCellularNoDirect, (error as? FFIError)?.isPairVerifyExpiredOrMismatched == true {
                    throw error
                }
            }
        }
        
        // 2. 交互式感知弹窗方案：若处于未连接 Wi-Fi (纯蜂窝) 环境且常规注入未通、且无可用热点直连时，启动断网卡点引导流程
        if allowInteractiveGlitchPrompt && isPureCellularNoDirect {
            NSLog("[SideRemoteInstaller] 📱 纯蜂窝免 Wi-Fi 环境常规注入未通，启动交互式断网感知注入流程...")
            
            await MainActor.run {
                AutoSignManager.shared.cellularGlitchStep = .waitingForTurnOff
                AutoSignManager.shared.statusMessage = "📱 请下拉控制中心轻点关闭「蜂窝网络」，App 会自动感知断网并注入..."
            }
            
            // 实时感知等待用户下拉控制中心关闭蜂窝网络 (零快捷指令跳转，100% 保持前台)
            let didTurnOff = await CellularNetworkChecker.shared.waitForCellularToTurnOff(timeoutSeconds: 40.0)
            let isGlitchActive = await MainActor.run { AutoSignManager.shared.cellularGlitchStep != .idle }
            
            if didTurnOff && isGlitchActive {
                await MainActor.run {
                    AutoSignManager.shared.cellularGlitchStep = .capturingHandshake
                    AutoSignManager.shared.statusMessage = "⚡️ 已检测到断网，正在趁系统网络切换缝隙注入描述文件..."
                }
                
                // 留出 0.8 秒让 iOS 内核调度本地虚拟网卡路由
                try? await Task.sleep(nanoseconds: 800_000_000)
                
                var injected = false
                for attempt in 1...2 {
                    self.disconnect()
                    do {
                        try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
                        injected = true
                        break
                    } catch {
                        lastError = error
                        NSLog("[SideRemoteInstaller] 交互式断网注入第 %d 次未通过: %@", attempt, error.localizedDescription)
                        if isInvalidHostIDError(error) {
                            break
                        }
                        if attempt == 1 {
                            try? await Task.sleep(nanoseconds: 600_000_000)
                        }
                    }
                }
                
                if injected {
                    NSLog("[SideRemoteInstaller] 🎉🎉 交互式断网卡点注入成功！")
                    await MainActor.run {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        AutoSignManager.shared.cellularGlitchStep = .idle
                    }
                    return
                } else {
                    await MainActor.run {
                        AutoSignManager.shared.cellularGlitchStep = .idle
                    }
                    throw lastError ?? fail("断网注入未通过，请先重新开启蜂窝网络，并检查当前回环 VPN 配置")
                }
            } else {
                NSLog("[SideRemoteInstaller] 等待关闭蜂窝网络超时或用户已取消")
                await MainActor.run {
                    AutoSignManager.shared.cellularGlitchStep = .idle
                }
                throw fail(isGlitchActive ? "等待关闭蜂窝网络超时，请重试" : "已取消断网续签")
            }
        }
        
        // 3. 最终常规重试一次 (若网络刚恢复或处于 Wi-Fi)
        do {
            try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
            NSLog("[SideRemoteInstaller] 🎉 兜底注入成功！")
            return
        } catch {
            lastError = error
            disconnect()
        }
        
        if let err = lastError {
            throw err
        }
    }
    
    /// 通用 RSD 子服务连接器：在 connectionLock 保护下原子建立/复用持久隧道，并在旧连接失效时自动重连
    private func connectSubServiceWithAutoHeal(
        pairing: PairingFile,
        serviceName: String,
        connector: (OpaquePointer, OpaquePointer, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    ) throws -> OpaquePointer {
        connectionLock.lock()
        defer { connectionLock.unlock() }

        let hadExistingConnection = (self.adapter != nil && self.handshake != nil)
        try ensureConnected(pairing: pairing)
        emitDiag("connectSubService(\(serviceName)) ensureConnected OK (reused=\(hadExistingConnection))")
        guard let adapter = self.adapter, let handshake = self.handshake else {
            throw fail("RemotePairing CDTunnel 隧道未建立")
        }

        let wrapServiceError: (FFIError) -> FFIError = { err in
            if serviceName == "debug_proxy",
               (err.isInvalidService || err.message.lowercased().contains("servicenotfound") || err.message.lowercased().contains("service not found")) {
                return self.fail("无法启动 debug_proxy 调试服务（\(err.message)）。请确认已在「设置 -> 隐私与安全性」开启开发者模式，并保持配对文件与网络通道可用；宿主会自动尝试挂载开发者镜像 (DDI)。")
            }
            return err
        }

        var client: OpaquePointer?
        if let firstErr = ffiError(connector(adapter, handshake, &client), "无法通过 RSD 建立 \(serviceName) 会话") {
            emitDiag("connectSubService(\(serviceName)) connector FAIL: \(firstErr.message)")
            if hadExistingConnection {
                NSLog("[SideRemoteInstaller] 🔄 复用的持久隧道在连接 %@ 时已失效 (%@)，正在自动重连新通道...", serviceName, firstErr.description)
                disconnect()
                RemotePairingPortDiscoverer.shared.invalidateAndRefresh()
                try ensureConnected(pairing: pairing)
                guard let newAdapter = self.adapter, let newHandshake = self.handshake else {
                    throw fail("RemotePairing CDTunnel 隧道未建立")
                }
                if let retryErr = ffiError(connector(newAdapter, newHandshake, &client), "无法通过 RSD 建立 \(serviceName) 会话") {
                    emitDiag("connectSubService(\(serviceName)) retry FAIL: \(retryErr.message)")
                    throw wrapServiceError(retryErr)
                }
            } else {
                throw wrapServiceError(firstErr)
            }
        }
        guard let validClient = client else {
            throw fail("\(serviceName) 客户端句柄为空")
        }
        emitDiag("connectSubService(\(serviceName)) OK")
        if serviceName == "debug_proxy" {
            ensureTXMRSDHeartbeatLocked()
        }
        return validClient
    }
    
    /// 桌面安装专用 AFC 连接器：优先直接复用免 Wi-Fi 持久通道；若尚未打通且处于纯蜂窝环境，自动支持断网卡点打通并持久保活
    private func connectAfcWithPersistenceAndGlitchSupport(
        pairing: PairingFile,
        onProgress: @escaping (String, Double) -> Void
    ) async throws -> OpaquePointer {
        var lastError: Error?
        let directLockdownAlreadyAvailable = pairing.hasLockdownCredentials && LoopbackVPNManager.shared.hasDirectLockdownChannel
        let isPureCellularNoDirect = CellularNetworkChecker.shared.isNoWiFi && !directLockdownAlreadyAvailable
        
        // 1. 优先直接复用现有持久通道或常规直连
        do {
            let afc = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "AFC") { adapter, handshake, outClient in
                SideFFI.connectRsd(adapter, handshake, outClient)
            }
            NSLog("[SideRemoteInstaller] 🎉 直接建立/复用 RSD AFC 传输通道成功！")
            return afc
        } catch {
            lastError = error
            NSLog("[SideRemoteInstaller] 初次建立 AFC 通道未通过: %@", error.localizedDescription)
            disconnect()
            if isInvalidHostIDError(error) {
                if !pairing.hasRemotePairingCredentials {
                    flagLockdownCredentialRejected(pairing: pairing)
                }
                throw error
            }
            if !isPureCellularNoDirect, let ffi = error as? FFIError, ffi.isPairVerifyExpiredOrMismatched {
                throw ffi
            }
        }
        
        // 1.1 非纯蜂窝下，若检测到本地 VPN 回环通道已激活，短暂等待路由收敛后重试一次
        if LoopbackVPNManager.shared.is10_7_LoopbackActive && !isPureCellularNoDirect {
            try? await Task.sleep(nanoseconds: 300_000_000)
            do {
                let afc = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "AFC") { adapter, handshake, outClient in
                    SideFFI.connectRsd(adapter, handshake, outClient)
                }
                return afc
            } catch {
                lastError = error
                disconnect()
                if isInvalidHostIDError(error) {
                    flagPairingCredentialRejected()
                    throw error
                }
                if let ffi = error as? FFIError, ffi.isPairVerifyExpiredOrMismatched {
                    throw ffi
                }
            }
        }
        
        // 2. 若处于纯蜂窝免 Wi-Fi 环境且尚未打通持久通道（且无热点直连），自动启动断网卡点感知引导打通隧道
        if isPureCellularNoDirect {
            NSLog("[SideRemoteInstaller] 📱 纯蜂窝免 Wi-Fi 环境安装应用，启动交互式断网感知打通持久通道...")
            onProgress("📱 请下拉控制中心关闭「蜂窝网络」以打通免 Wi-Fi 安装通道...", 0.16)
            
            await MainActor.run {
                AutoSignManager.shared.cellularGlitchStep = .waitingForTurnOff
                AutoSignManager.shared.statusMessage = "📱 请下拉控制中心轻点关闭「蜂窝网络」，App 会自动打通安装通道..."
            }
            
            let didTurnOff = await CellularNetworkChecker.shared.waitForCellularToTurnOff(timeoutSeconds: 40.0)
            let isGlitchActive = await MainActor.run { AutoSignManager.shared.cellularGlitchStep != .idle }
            
            if didTurnOff && isGlitchActive {
                await MainActor.run {
                    AutoSignManager.shared.cellularGlitchStep = .capturingHandshake
                    AutoSignManager.shared.statusMessage = "⚡️ 已检测到断网，正在趁隙锁定本地安装通道..."
                }
                
                try? await Task.sleep(nanoseconds: 800_000_000)
                self.disconnect()
                
                do {
                    let afc = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "AFC") { adapter, handshake, outClient in
                        SideFFI.connectRsd(adapter, handshake, outClient)
                    }
                    NSLog("[SideRemoteInstaller] 🎉🎉 免 Wi-Fi 断网卡点成功打通 AFC 安装通道（通道已持久保活）！")
                    await MainActor.run {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        AutoSignManager.shared.cellularGlitchStep = .idle
                        GnoixToastCenter.shared.showSuccess("本地通道已打通并开始安装，可重新开启蜂窝网络", title: "通道已锁定")
                    }
                    return afc
                } catch {
                    lastError = error
                    await MainActor.run {
                        AutoSignManager.shared.cellularGlitchStep = .idle
                    }
                    if isInvalidHostIDError(error) {
                        flagPairingCredentialRejected()
                    }
                    throw error
                }
            } else {
                await MainActor.run {
                    AutoSignManager.shared.cellularGlitchStep = .idle
                }
                throw fail(isGlitchActive ? "等待关闭蜂窝网络超时，请重试" : "已取消断网安装")
            }
        }
        
        // 3. 最终兜底重试
        do {
            return try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "AFC") { adapter, handshake, outClient in
                SideFFI.connectRsd(adapter, handshake, outClient)
            }
        } catch {
            lastError = error
            disconnect()
            if isInvalidHostIDError(error) {
                if !pairing.hasRemotePairingCredentials {
                    flagLockdownCredentialRejected(pairing: pairing)
                }
                throw error
            }
            throw lastError ?? error
        }
    }

    /// 确保免 VPN / 局域网 Lockdown 62078 会话具备活跃的 com.apple.mobile.heartbeat（Marco/Polo）。
    /// 遵循 connectionLock -> txmSessionsLock 锁序，startHeartbeat / stop() 均在锁外执行避免阻塞。
    private func ensureLockdownHeartbeat(provider: OpaquePointer, deviceIP: String, forceRefresh: Bool = false) {
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let supportsHeartbeat = (osVer.majorVersion > 17)
            || (osVer.majorVersion == 17 && osVer.minorVersion >= 4)
        guard supportsHeartbeat else { return }

        var oldHBToStop: LockdownHeartbeat? = nil
        connectionLock.lock()
        let current = self.heartbeat
        if !forceRefresh, let current, current.isAlive, current.deviceIP == deviceIP {
            connectionLock.unlock()
            return
        }
        if hasActiveTXMSession(), let current, current.isAlive {
            connectionLock.unlock()
            return
        }
        if let current {
            oldHBToStop = current
            self.heartbeat = nil
        }
        connectionLock.unlock()

        oldHBToStop?.stop()

        guard let newHeartbeat = startHeartbeat(provider, deviceIP: deviceIP) else {
            return
        }

        var discardNewHB = false
        connectionLock.lock()
        if let existing = self.heartbeat, existing.isAlive {
            discardNewHB = true
        } else {
            self.heartbeat = newHeartbeat
            if self.connectedDeviceIP == nil {
                self.connectedDeviceIP = deviceIP
            }
        }
        connectionLock.unlock()

        if discardNewHB {
            newHeartbeat.stop()
        }
    }

    /// 建立传统 Lockdown (62078) Provider 句柄，专供 iOS 16 ~ 17.3.1 等未开放 CoreDeviceProxy 的系统直连 misagent 服务
    private func createLockdownProvider(pairing: PairingFile, forceRefreshHeartbeat: Bool = false) throws -> OpaquePointer {
        guard pairing.hasLockdownCredentials else {
            throw fail("配对文件不含传统 Lockdown 证书")
        }
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("SideRemoteInstaller")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let pairingPath = tmpDir.appendingPathComponent("pairing_record_lockdown.plist").path

        var plistDict: [String: Any] = [:]
        if let raw = pairing.rawData,
           let parsed = (try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil)) as? [String: Any] {
            plistDict = parsed
        } else {
            if let hc = pairing.hostCertificateData { plistDict["HostCertificate"] = hc }
            if let hk = pairing.hostPrivateKeyData { plistDict["HostPrivateKey"] = hk }
            if let dc = pairing.deviceCertificateData { plistDict["DeviceCertificate"] = dc }
            if let rc = pairing.rootCertificateData { plistDict["RootCertificate"] = rc }
            if let buid = pairing.systemBUID { plistDict["SystemBUID"] = buid }
            if let hid = pairing.hostID { plistDict["HostID"] = hid }
        }
        let data = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: pairingPath), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // 第 0 批 hotd0g：临时配对 plist 用后即删
        defer { try? FileManager.default.removeItem(atPath: pairingPath) }

        var candidateIPs: [String] = NetworkInterface.directLockdownCandidates().map { "::ffff:\($0.address)" }
        if !candidateIPs.contains("10.7.0.1") {
            candidateIPs.append("10.7.0.1")
        }
        if let uip = LoopbackVPNManager.shared.getActiveUtunInfo().ipAddress {
            let parts = uip.split(separator: ".")
            if parts.count == 4 {
                let gw = "\(parts[0]).\(parts[1]).\(parts[2]).1"
                if !candidateIPs.contains(gw) { candidateIPs.append(gw) }
            }
            if !candidateIPs.contains(uip) { candidateIPs.append(uip) }
        }
        if !CellularNetworkChecker.shared.isNoWiFi {
            for host in getTunnelHostCandidates() where !candidateIPs.contains(host) {
                candidateIPs.append(host)
            }
        }
        if !candidateIPs.contains("127.0.0.1") {
            candidateIPs.append("127.0.0.1")
        }

        var lastError: Error?
        for ip in candidateIPs {
            guard LoopbackVPNManager.isHostPortReachable(host: ip, ports: [Int(Self.lockdownPort)], timeoutSeconds: 0.3) else {
                continue
            }
            var pf: OpaquePointer?
            let readErr = pairingPath.withCString { p in
                SideFFI.idevicePairingFileRead(p, &pf)
            }
            if let err = ffiError(readErr, "无法读取 Lockdown 凭证") {
                lastError = err
                continue
            }
            guard let pairingHandle = pf else { continue }

            let provResult: (provider: OpaquePointer?, error: UnsafeMutablePointer<IdeviceFfiError>?)
            do {
                provResult = try makeTcpProvider(deviceIP: ip, pairingFile: pairingHandle, label: "Gnoix")
            } catch {
                SideFFI.idevicePairingFileFree(pairingHandle)
                lastError = error
                continue
            }
            if let err = ffiError(provResult.error, "idevice_tcp_provider_new 失败") {
                SideFFI.idevicePairingFileFree(pairingHandle)
                lastError = err
                continue
            }
            if let provider = provResult.provider {
                NSLog("[SideRemoteInstaller] ✅ 已建立原生 Lockdown Provider 直连 (%@:62078)", ip)
                ensureLockdownHeartbeat(provider: provider, deviceIP: ip, forceRefresh: forceRefreshHeartbeat)
                return provider
            }
        }
        throw lastError ?? fail("无法通过 62078 端口建立原生 Lockdown 会话")
    }

    private func installProfileUsingMisagentClient(
        _ client: OpaquePointer,
        profileData: Data,
        pairing: PairingFile,
        channelLabel: String,
        reconnectCleanClient: () -> OpaquePointer?
    ) throws {
        // 解析描述文件元数据与设备白名单（仅解析一次，供日志与安装后清理复用）
        var targetUUID: String? = nil
        var targetAppId: String? = nil
        if let plistData = SigningEngine.shared.extractPlistFromMobileProvision(profileData),
           let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] {
            let devs = plist["ProvisionedDevices"] as? [String] ?? []
            let uuid = plist["UUID"] as? String ?? "未知"
            let appID = (plist["Entitlements"] as? [String: Any])?["application-identifier"] as? String ?? "未知"
            let certs = plist["DeveloperCertificates"] as? [Data] ?? []
            targetUUID = plist["UUID"] as? String
            targetAppId = (plist["Entitlements"] as? [String: Any])?["application-identifier"] as? String
            NSLog("[SideRemoteInstaller] 准备注入描述文件 (%@): UUID=%@, AppID=%@, 包含证书数=%ld, 包含授权设备数=%ld", channelLabel, uuid, appID, certs.count, devs.count)
            if !devs.isEmpty && !devs.contains(where: { $0.caseInsensitiveCompare(pairing.udid) == .orderedSame }) {
                NSLog("[SideRemoteInstaller] ⚠️ 严重警告：待注入描述文件的设备白名单中不包含当前真机设备 (UDID: %@)！这会导致系统拒绝安装并报 0xe8008015", pairing.udid)
            }
        }

        // 第一步：先直接注入新描述文件；失败则立刻抛出，绝不删除设备上当前可用的旧描述文件。
        NSLog("[SideRemoteInstaller] %@ misagent 会话就绪，正在注入 7 天描述文件 (大小: %d 字节)...", channelLabel, profileData.count)
        guard let installFn = SideFFI.misagentInstall else {
            throw fail("底层 IDevice 框架中未找到 misagent_install 符号")
        }

        let installErr = profileData.withUnsafeBytes { rawBuf -> UnsafeMutablePointer<IdeviceFfiError>? in
            guard let baseAddress = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            return installFn(client, baseAddress, profileData.count)
        }

        try check(installErr, "misagent 描述文件安装失败")
        NSLog("[SideRemoteInstaller] 🎉 7 天描述文件成功通过 %@ misagent 注入 iOS 系统！", channelLabel)

        // 第二步（善后）：仅在新描述文件安装成功后，清理同 AppId 的旧描述文件与过期描述文件。
        // 严格跳过 targetUUID，避免误删刚安装好的新描述文件；清理失败仅记录警告，不影响已成功的注入结果。
        if let removeFn = SideFFI.misagentRemove {
            var cleanClient: OpaquePointer? = nil
            let cleanupClient: OpaquePointer
            if let cc = reconnectCleanClient() {
                cleanClient = cc
                cleanupClient = cc
            } else {
                NSLog("[SideRemoteInstaller] ⚠️ 后置清理未能建立独立 misagent 会话，复用当前会话尝试清理旧描述文件")
                cleanupClient = client
            }
            defer {
                if let cc = cleanClient {
                    _ = SideFFI.misagentClientFree(cc)
                }
            }

            var outProfiles: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>? = nil
            var outLens: UnsafeMutablePointer<Int>? = nil
            var count: Int = 0
            let copyErr = SideFFI.misagentCopyAll(cleanupClient, &outProfiles, &outLens, &count)
            if copyErr == nil, count > 0, let profiles = outProfiles, let lens = outLens {
                defer { SideFFI.misagentFreeProfiles(profiles, lens, count) }
                for i in 0..<count {
                    if let p = profiles[i], lens[i] > 0 {
                        let existData = Data(bytes: p, count: lens[i])
                        if let plistData = SigningEngine.shared.extractPlistFromMobileProvision(existData),
                           let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] {
                            let existUUID = plist["UUID"] as? String ?? ""
                            // 严格跳过刚安装的新描述文件
                            if existUUID.isEmpty || (targetUUID != nil && existUUID == targetUUID!) {
                                continue
                            }
                            let expDate = plist["ExpirationDate"] as? Date
                            let isExpired = expDate != nil && expDate! < Date()

                            var isSameAppId = false
                            if let targetAppId = targetAppId,
                               let ent = plist["Entitlements"] as? [String: Any],
                               let existAppId = ent["application-identifier"] as? String,
                               existAppId == targetAppId {
                                isSameAppId = true
                            }

                            if isSameAppId || isExpired {
                                NSLog("[SideRemoteInstaller] 安装后清理旧/过期描述文件 UUID: %@ (同AppId: %d, 已过期: %d)",
                                      existUUID, isSameAppId ? 1 : 0, isExpired ? 1 : 0)
                                if let rmErr = ffiError(removeFn(cleanupClient, existUUID.cString(using: .utf8)), "移除旧描述文件失败") {
                                    NSLog("[SideRemoteInstaller] ⚠️ 清理旧描述文件 %@ 失败（不影响已注入的新描述文件）: %@", existUUID, rmErr.description)
                                }
                            }
                        }
                    }
                }
            } else if let err = ffiError(copyErr, "枚举旧描述文件失败") {
                NSLog("[SideRemoteInstaller] ⚠️ 后置清理枚举描述文件失败（不影响已注入的新描述文件）: %@", err.description)
            }
        }
    }

    private func performInstallProvisioningProfile(profileData: Data, pairing: PairingFile, fastFailSingleAttempt: Bool = false) throws {
        // 1. 若具备 Classic Lockdown 凭证，优先走原生 IDevice Lockdown 62078 直连（内核 TCP，~50ms），
        //    彻底避开 CoreDeviceProxy 用户态 jktcp 栈在 misagent 写入时的 18s 超时，也不干扰 TXMDebugger 的 RSD 隧道。
        //    最多尝试 2 次：首次复用/按需新建 heartbeat，若因旧心跳失效被系统挂断（early eof），则强制重建心跳后重试一次；
        //    纯 5G 断网前快探仅试 1 次，避免重复等待心跳超时。
        if pairing.hasLockdownCredentials, let lockdownMisagentFn = SideFFI.misagentConnect {
            let maxAttempts = fastFailSingleAttempt ? 1 : 2
            for attempt in 1...maxAttempts {
                let forceRefresh = (attempt == 2)
                do {
                    NSLog("[SideRemoteInstaller] 正在通过原生 Lockdown 62078 建立 misagent 会话%@...",
                          forceRefresh ? "（强制刷新心跳重试）" : "")
                    let provider = try createLockdownProvider(pairing: pairing, forceRefreshHeartbeat: forceRefresh)
                    defer { SideFFI.ideviceProviderFree(provider) }

                    var lockdownClient: OpaquePointer?
                    if let connErr = ffiError(lockdownMisagentFn(provider, &lockdownClient), "无法通过原生 Lockdown 建立 misagent 会话") {
                        throw connErr
                    }
                    guard let validClient = lockdownClient else {
                        throw fail("原生 Lockdown misagent 句柄为空")
                    }
                    defer { _ = SideFFI.misagentClientFree(validClient) }

                    try installProfileUsingMisagentClient(validClient, profileData: profileData, pairing: pairing, channelLabel: "Lockdown") {
                        var cc: OpaquePointer? = nil
                        if lockdownMisagentFn(provider, &cc) == nil {
                            return cc
                        }
                        return nil
                    }
                    return
                } catch {
                    if attempt == 1 {
                        NSLog("[SideRemoteInstaller] 原生 Lockdown 62078 misagent 首次未就绪 (%@)，尝试刷新心跳重试...", error.localizedDescription)
                    } else {
                        NSLog("[SideRemoteInstaller] 原生 Lockdown 62078 misagent 未就绪 (%@)，回退 RSD misagent...", error.localizedDescription)
                    }
                }
            }
        }

        // 2. 回退 RSD misagent（或纯 RemotePairing 凭证直走此分支）
        NSLog("[SideRemoteInstaller] 正在通过 RSD 建立 misagent 会话...")
        let client = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "misagent") { adapter, handshake, outClient in
            SideFFI.misagentConnectRsd(adapter, handshake, outClient)
        }
        guard let adapter = self.adapter, let handshake = self.handshake else {
            _ = SideFFI.misagentClientFree(client)
            throw fail("RemotePairing CDTunnel 隧道未建立")
        }
        defer { _ = SideFFI.misagentClientFree(client) }

        try installProfileUsingMisagentClient(client, profileData: profileData, pairing: pairing, channelLabel: "RSD") {
            var cc: OpaquePointer? = nil
            if SideFFI.misagentConnectRsd(adapter, handshake, &cc) == nil {
                return cc
            }
            return nil
        }
    }
    
    // MARK: - 从真机设备查询所有已安装的 Provisioning Profiles (用于精准检测活跃应用槽位与外部 App)
    public func fetchInstalledProfiles(pairing: PairingFile) async throws -> [Data] {
        NSLog("[SideRemoteInstaller] 正在连接 misagent 服务读取设备描述文件列表...")
        var lockdownProvider: OpaquePointer?
        var resolvedClient: OpaquePointer? = nil
        defer {
            if let c = resolvedClient {
                _ = SideFFI.misagentClientFree(c)
            }
            if let p = lockdownProvider {
                SideFFI.ideviceProviderFree(p)
            }
        }

        // 优先原生 Lockdown 62078 直连（~50ms），失败再回退 RSD
        if pairing.hasLockdownCredentials, let lockdownMisagentFn = SideFFI.misagentConnect {
            var candidateProvider: OpaquePointer? = nil
            do {
                let provider = try createLockdownProvider(pairing: pairing)
                candidateProvider = provider
                var lc: OpaquePointer?
                if let err = ffiError(lockdownMisagentFn(provider, &lc), "Lockdown misagent 连接失败") {
                    throw err
                }
                guard let valid = lc else {
                    throw fail("Lockdown misagent 句柄为空")
                }
                lockdownProvider = provider
                candidateProvider = nil
                resolvedClient = valid
            } catch {
                if let candidateProvider {
                    SideFFI.ideviceProviderFree(candidateProvider)
                }
                NSLog("[SideRemoteInstaller] 原生 Lockdown 62078 读取描述文件未就绪 (%@)，回退 RSD...", error.localizedDescription)
            }
        }

        if resolvedClient == nil {
            resolvedClient = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "misagent") { adapter, handshake, outClient in
                SideFFI.misagentConnectRsd(adapter, handshake, outClient)
            }
        }

        guard let client = resolvedClient else {
            throw fail("无法建立 misagent 会话")
        }
        
        var outProfiles: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>? = nil
        var outLens: UnsafeMutablePointer<Int>? = nil
        var count: Int = 0
        
        let copyErr = SideFFI.misagentCopyAll(client, &outProfiles, &outLens, &count)
        try check(copyErr, "misagent_copy_all 获取描述文件列表失败")
        
        guard count > 0, let profiles = outProfiles, let lens = outLens else {
            NSLog("[SideRemoteInstaller] 设备未返回任何已安装的描述文件")
            return []
        }
        defer {
            SideFFI.misagentFreeProfiles(profiles, lens, count)
        }
        
        var results: [Data] = []
        for i in 0..<count {
            if let p = profiles[i] {
                let len = lens[i]
                if len > 0 {
                    let data = Data(bytes: p, count: len)
                    results.append(data)
                }
            }
        }
        NSLog("[SideRemoteInstaller] 🎉 成功从真机设备读取到 %d 个 Provisioning Profiles", results.count)
        return results
    }

    // MARK: - 从真机设备查询所有真实已安装在桌面的第三方应用程序 Bundle Identifier (SpringBoard 真实应用列表)
    public func fetchInstalledBundleIDs(pairing: PairingFile) async throws -> [String] {
        NSLog("[SideRemoteInstaller] 正在连接 installation_proxy 查询设备真实安装的应用程序...")
        var lockdownProvider: OpaquePointer?
        var resolvedIP: OpaquePointer? = nil
        defer {
            if let ip = resolvedIP {
                _ = SideFFI.installationProxyClientFree(ip)
            }
            if let p = lockdownProvider {
                SideFFI.ideviceProviderFree(p)
            }
        }

        // 优先原生 Lockdown 62078 直连（~50ms），失败再回退 RSD
        if pairing.hasLockdownCredentials, let ipLockdownFn = SideFFI.installationProxyConnect {
            var candidateProvider: OpaquePointer? = nil
            do {
                let provider = try createLockdownProvider(pairing: pairing)
                candidateProvider = provider
                var lcIP: OpaquePointer?
                if let err = ffiError(ipLockdownFn(provider, &lcIP), "Lockdown installation_proxy 连接失败") {
                    throw err
                }
                guard let valid = lcIP else {
                    throw fail("Lockdown installation_proxy 句柄为空")
                }
                lockdownProvider = provider
                candidateProvider = nil
                resolvedIP = valid
            } catch {
                if let candidateProvider {
                    SideFFI.ideviceProviderFree(candidateProvider)
                }
                NSLog("[SideRemoteInstaller] 原生 Lockdown 62078 查询应用列表未就绪 (%@)，回退 RSD...", error.localizedDescription)
            }
        }

        if resolvedIP == nil {
            resolvedIP = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "installation_proxy") { adapter, handshake, outClient in
                SideFFI.installationProxyConnectRsd(adapter, handshake, outClient)
            }
        }

        guard let ip = resolvedIP else {
            throw fail("无法建立 installation_proxy 会话")
        }
        
        var outResult: UnsafeMutablePointer<OpaquePointer?>? = nil
        var outLen: Int = 0
        
        let err = "User".withCString { userType in
            SideFFI.installationProxyGetApps(ip, userType, nil, 0, &outResult, &outLen)
        }
        try check(err, "installation_proxy_get_apps 获取设备应用列表失败")
        
        guard outLen > 0, let plists = outResult else {
            NSLog("[SideRemoteInstaller] 设备返回的已安装应用列表为空")
            return []
        }
        
        var installedIDs: [String] = []
        for i in 0..<outLen {
            guard let plist = plists[i] else { continue }
            
            var extractedBundleID: String? = nil
            // 1. 优先使用同源 SideInstallerFFI 的 plist_dict_get_item + plist_get_string_val 直接读取
            "CFBundleIdentifier".withCString { keyPtr in
                if let itemNode = SideFFI.plistDictGetItem(plist, keyPtr) {
                    var strPtr: UnsafeMutablePointer<CChar>? = nil
                    SideFFI.plistGetStringVal(itemNode, &strPtr)
                    if let s = strPtr {
                        extractedBundleID = String(cString: s)
                        SideFFI.plistMemFree(s)
                    }
                }
            }
            
            // 2. 备用：使用同源 plist_to_bin 序列化为二进制 Plist 解析
            if extractedBundleID == nil {
                var binPtr: UnsafeMutablePointer<CChar>? = nil
                var binLen: UInt32 = 0
                if SideFFI.plistToBin(plist, &binPtr, &binLen) == 0, let ptr = binPtr, binLen > 0 {
                    let data = Data(bytes: ptr, count: Int(binLen))
                    SideFFI.plistMemFree(ptr)
                    if let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
                       let bID = dict["CFBundleIdentifier"] as? String {
                        extractedBundleID = bID
                    }
                }
            }
            
            if let bundleID = extractedBundleID, !bundleID.isEmpty {
                installedIDs.append(bundleID)
            }
            SideFFI.plistFree(UnsafeMutableRawPointer(plist))
        }
        
        NSLog("[SideRemoteInstaller] 🎉 成功从设备查询到 %d 个真实安装的 User 应用: %@", installedIDs.count, installedIDs.joined(separator: ", "))
        return installedIDs
    }

    // MARK: - 从真机设备桌面彻底卸载 App (调用 installation_proxy_uninstall + 清理残留 profile)
    public func uninstallApp(bundleID: String, pairing: PairingFile) async throws {
        NSLog("[SideRemoteInstaller] 正在连接 installation_proxy 服务准备卸载应用: %@", bundleID)
        var lockdownProvider: OpaquePointer?
        var resolvedIP: OpaquePointer? = nil
        var usedLockdown = false
        defer {
            if let ip = resolvedIP {
                _ = SideFFI.installationProxyClientFree(ip)
            }
            if let p = lockdownProvider {
                SideFFI.ideviceProviderFree(p)
            }
        }

        // 优先原生 Lockdown 62078 直连（避免 jktcp 用户态栈卡死）
        if pairing.hasLockdownCredentials, let ipLockdownFn = SideFFI.installationProxyConnect {
            var candidateProvider: OpaquePointer? = nil
            do {
                let provider = try createLockdownProvider(pairing: pairing)
                candidateProvider = provider
                var lcIP: OpaquePointer?
                if let err = ffiError(ipLockdownFn(provider, &lcIP), "Lockdown installation_proxy 连接失败") {
                    throw err
                }
                guard let valid = lcIP else {
                    throw fail("Lockdown installation_proxy 句柄为空")
                }
                lockdownProvider = provider
                candidateProvider = nil
                resolvedIP = valid
                usedLockdown = true
            } catch {
                if let candidateProvider {
                    SideFFI.ideviceProviderFree(candidateProvider)
                }
                NSLog("[SideRemoteInstaller] 原生 Lockdown 62078 卸载连接未就绪 (%@)，回退 RSD...", error.localizedDescription)
            }
        }

        if resolvedIP == nil {
            resolvedIP = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "installation_proxy") { adapter, handshake, outClient in
                SideFFI.installationProxyConnectRsd(adapter, handshake, outClient)
            }
        }

        guard let ip = resolvedIP else {
            throw fail("无法建立 installation_proxy 会话")
        }

        guard let uninstallFn = SideFFI.installationProxyUninstall else {
            throw fail("底层 IDevice 框架中未找到 installation_proxy_uninstall 符号")
        }
        
        NSLog("[SideRemoteInstaller] 🚀 正在调用 installation_proxy_uninstall 彻底卸载应用: %@ (Lockdown模式=%d)", bundleID, usedLockdown ? 1 : 0)
        let uninstErr = bundleID.withCString { bId in
            uninstallFn(ip, bId, nil)
        }
        try check(uninstErr, "桌面卸载应用失败 (\(bundleID))")
        NSLog("[SideRemoteInstaller] 🎉 设备已成功卸载应用: %@", bundleID)
        
        // 辅助步骤：清理该应用对应的 Provisioning Profile，释放配额
        do {
            var client: OpaquePointer?
            let connectOK: Bool
            if usedLockdown, let provider = lockdownProvider, let lockdownMisagentFn = SideFFI.misagentConnect {
                connectOK = (lockdownMisagentFn(provider, &client) == nil)
            } else if let adapter = self.adapter, let handshake = self.handshake {
                connectOK = (SideFFI.misagentConnectRsd(adapter, handshake, &client) == nil)
            } else {
                connectOK = false
            }
            if connectOK, let client = client {
                defer { _ = SideFFI.misagentClientFree(client) }
                if let removeFn = SideFFI.misagentRemove {
                    let profiles = try await fetchInstalledProfiles(pairing: pairing)
                    for pData in profiles {
                        if let plistData = SigningEngine.shared.extractPlistFromMobileProvision(pData),
                           let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] {
                            let ent = plist["Entitlements"] as? [String: Any]
                            let appID = ent?["application-identifier"] as? String ?? ""
                            let uuid = plist["UUID"] as? String ?? ""
                            if (appID.hasSuffix(".\(bundleID)") || appID == bundleID) && !uuid.isEmpty {
                                NSLog("[SideRemoteInstaller] 正在同步清理残留描述文件 UUID: %@", uuid)
                                _ = uuid.withCString { removeFn(client, $0) }
                            }
                        }
                    }
                }
            }
        } catch {
            NSLog("[SideRemoteInstaller] 清理残留 profile 警告: %@", error.localizedDescription)
        }
    }

    // MARK: - 休眠前备份 / 恢复后还原应用沙盒数据（HouseArrest + AFC，对齐 SideStore 无损休眠机制）

    /// 连接目标应用的 HouseArrest 容器并获取 AFC 句柄（优先 VendContainer 全量访问 Documents + Library，失败时回退 VendDocuments）
    private func openAppContainerAFC(bundleID: String, pairing: PairingFile) throws -> (afc: OpaquePointer, isFullContainer: Bool) {
        guard let haConnectFn = SideFFI.houseArrestConnectRsd,
              let vendContainerFn = SideFFI.houseArrestVendContainer,
              let vendDocumentsFn = SideFFI.houseArrestVendDocuments else {
            throw fail("底层 IDevice 框架缺少 house_arrest 符号")
        }

        // 1. 优先 VendContainer（所有自签开发证书应用均支持，可完整读写 Documents + Library）
        let haClient1 = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "house_arrest") { adapter, handshake, outClient in
            haConnectFn(adapter, handshake, outClient)
        }
        var afcPtr: OpaquePointer?
        let err1 = bundleID.withCString { bId in
            vendContainerFn(haClient1, bId, &afcPtr)
        }
        if err1 == nil, let afc = afcPtr {
            return (afc, true)
        }
        if let err1 {
            _ = ffiError(err1, "house_arrest_vend_container(\(bundleID))")
        }

        // 2. 回退 VendDocuments（仅访问 Documents，需新建连接因为前一次 vend 已消耗/关闭原流）
        let haClient2 = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "house_arrest") { adapter, handshake, outClient in
            haConnectFn(adapter, handshake, outClient)
        }
        var docAfcPtr: OpaquePointer?
        let err2 = bundleID.withCString { bId in
            vendDocumentsFn(haClient2, bId, &docAfcPtr)
        }
        if err2 == nil, let afc = docAfcPtr {
            return (afc, false)
        }
        try check(err2, "无法挂载应用沙盒容器 (\(bundleID))")
        throw fail("无法挂载应用沙盒容器 (\(bundleID))")
    }

    /// 休眠前：通过 HouseArrest + AFC 将目标应用的 Documents 与 Library 沙盒数据完整备份到本地目录
    public func backupAppContainerData(bundleID: String, to destinationDir: URL, pairing: PairingFile) async throws -> Int {
        guard let listFn = SideFFI.afcListDirectory,
              let statFn = SideFFI.afcGetFileInfo,
              let statFreeFn = SideFFI.afcFileInfoFree,
              let readEntireFn = SideFFI.afcFileReadEntire,
              let readFreeFn = SideFFI.afcFileReadDataFree,
              let strFreeFn = SideFFI.ideviceStringFree,
              let sliceFreeFn = SideFFI.ideviceOuterSliceFree else {
            throw fail("底层 IDevice 框架缺少 AFC 读取符号")
        }

        let (afc, isFullContainer) = try openAppContainerAFC(bundleID: bundleID, pairing: pairing)
        defer { SideFFI.clientFree(afc) }

        let fm = FileManager.default
        try? fm.removeItem(at: destinationDir)
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let skippedPaths: Set<String> = [
            "/Library/Caches",
            "/Library/SplashBoard",
            "/Library/Snapshots",
            "/Library/Saved Application State",
            "/tmp",
            "/SystemData"
        ]

        var backedUpCount = 0

        func listDir(_ remotePath: String) -> [String] {
            var rawEntries: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
            var count: Int = 0
            let err = remotePath.withCString { p in
                listFn(afc, p, &rawEntries, &count)
            }
            if let err {
                _ = ffiError(err, "afc_list_directory(\(remotePath))")
                return []
            }
            guard let rawEntries, count > 0 else { return [] }
            defer {
                for i in 0..<count {
                    if let s = rawEntries[i] { strFreeFn(s) }
                }
                sliceFreeFn(UnsafeMutableRawPointer(rawEntries), count)
            }
            var names: [String] = []
            names.reserveCapacity(count)
            for i in 0..<count {
                if let s = rawEntries[i] {
                    let name = String(cString: s)
                    if name != "." && name != ".." {
                        names.append(name)
                    }
                }
            }
            return names
        }

        func statPath(_ remotePath: String) -> (isDir: Bool, isRegularFile: Bool, size: Int)? {
            var info = SideFFI.RawAfcFileInfo()
            let err: UnsafeMutablePointer<IdeviceFfiError>? = withUnsafeMutablePointer(to: &info) { ptr in
                remotePath.withCString { p in
                    statFn(afc, p, UnsafeMutableRawPointer(ptr))
                }
            }
            if let err {
                _ = ffiError(err, "afc_get_file_info(\(remotePath))")
                return nil
            }
            defer {
                withUnsafeMutablePointer(to: &info) { ptr in
                    statFreeFn(UnsafeMutableRawPointer(ptr))
                }
            }
            let ifmt = info.st_ifmt.map { String(cString: $0) } ?? ""
            return (ifmt == "S_IFDIR", ifmt == "S_IFREG", Int(info.size))
        }

        func downloadRecursive(remoteDir: String, localDir: URL, depth: Int) {
            guard depth <= 16 else { return }
            if skippedPaths.contains(remoteDir) { return }
            try? fm.createDirectory(at: localDir, withIntermediateDirectories: true)

            for name in listDir(remoteDir) {
                let remoteChild = remoteDir == "/" ? "/\(name)" : "\(remoteDir)/\(name)"
                if skippedPaths.contains(remoteChild) { continue }
                let localChild = localDir.appendingPathComponent(name)
                guard let st = statPath(remoteChild) else { continue }
                if st.isDir {
                    downloadRecursive(remoteDir: remoteChild, localDir: localChild, depth: depth + 1)
                } else if st.isRegularFile {
                    // 跳过超过 200MB 的超大单文件防止内存峰值过高
                    guard st.size <= 200 * 1024 * 1024 else { continue }
                    var fileHandle: OpaquePointer?
                    let openErr = remoteChild.withCString { p in
                        SideFFI.fileOpen(afc, p, AfcRdOnly, &fileHandle)
                    }
                    if let openErr {
                        _ = ffiError(openErr, "afc_file_open(\(remoteChild))")
                        continue
                    }
                    guard let fh = fileHandle else { continue }
                    defer { _ = SideFFI.fileClose(fh) }

                    var dataPtr: UnsafeMutablePointer<UInt8>?
                    var dataLen: Int = 0
                    let readErr = readEntireFn(fh, &dataPtr, &dataLen)
                    if let readErr {
                        _ = ffiError(readErr, "afc_file_read_entire(\(remoteChild))")
                        continue
                    }
                    defer {
                        if let dataPtr { readFreeFn(dataPtr, dataLen) }
                    }
                    let fileData: Data = (dataPtr != nil && dataLen > 0)
                        ? Data(bytes: dataPtr!, count: dataLen)
                        : Data()
                    do {
                        try fileData.write(to: localChild, options: .atomic)
                        backedUpCount += 1
                    } catch {
                        NSLog("[SideRemoteInstaller] 写入备份文件失败 %@: %@", localChild.path, error.localizedDescription)
                    }
                }
            }
        }

        let rootsToBackup = isFullContainer ? ["/Documents", "/Library"] : ["/Documents"]
        for root in rootsToBackup {
            if statPath(root)?.isDir == true {
                let relName = String(root.dropFirst()) // "Documents" / "Library"
                downloadRecursive(remoteDir: root, localDir: destinationDir.appendingPathComponent(relName), depth: 0)
            }
        }

        NSLog("[SideRemoteInstaller] ✅ 已备份应用《%@》沙盒数据 (%d 个文件, fullContainer=%@)", bundleID, backedUpCount, isFullContainer ? "YES" : "NO")
        return backedUpCount
    }

    /// 恢复激活后：通过 HouseArrest + AFC 将本地备份的 Documents / Library 数据无损写回应用沙盒容器
    public func restoreAppContainerData(bundleID: String, from sourceDir: URL, pairing: PairingFile) async throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceDir.path) else { return 0 }

        let (afc, isFullContainer) = try openAppContainerAFC(bundleID: bundleID, pairing: pairing)
        defer { SideFFI.clientFree(afc) }

        var restoredCount = 0
        let chunkSize = 512 * 1024

        func uploadRecursive(localDir: URL, remoteDir: String) {
            _ = remoteDir.withCString { SideFFI.makeDirectory(afc, $0) }
            guard let items = try? fm.contentsOfDirectory(at: localDir, includingPropertiesForKeys: [.isDirectoryKey], options: []) else {
                return
            }
            for itemURL in items {
                let name = itemURL.lastPathComponent
                let remoteChild = "\(remoteDir)/\(name)"
                let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    uploadRecursive(localDir: itemURL, remoteDir: remoteChild)
                } else {
                    guard let data = try? Data(contentsOf: itemURL) else { continue }
                    var fileHandle: OpaquePointer?
                    let openErr = remoteChild.withCString { p in
                        SideFFI.fileOpen(afc, p, AfcWrOnly, &fileHandle)
                    }
                    if let openErr {
                        _ = ffiError(openErr, "afc_file_open_write(\(remoteChild))")
                        continue
                    }
                    guard let fh = fileHandle else { continue }
                    defer { _ = SideFFI.fileClose(fh) }

                    var offset = 0
                    var writeOK = true
                    while offset < data.count {
                        let end = min(offset + chunkSize, data.count)
                        let sub = data[offset..<end]
                        let wErr = sub.withUnsafeBytes { rawBuf -> UnsafeMutablePointer<IdeviceFfiError>? in
                            guard let base = rawBuf.baseAddress else { return nil }
                            return SideFFI.fileWrite(fh, base, sub.count)
                        }
                        if let wErr {
                            _ = ffiError(wErr, "afc_file_write(\(remoteChild))")
                            writeOK = false
                            break
                        }
                        offset = end
                    }
                    if writeOK {
                        restoredCount += 1
                    }
                }
            }
        }

        let rootsToRestore = isFullContainer ? ["Documents", "Library"] : ["Documents"]
        for rootName in rootsToRestore {
            let localRoot = sourceDir.appendingPathComponent(rootName)
            if fm.fileExists(atPath: localRoot.path) {
                uploadRecursive(localDir: localRoot, remoteDir: "/\(rootName)")
            }
        }

        NSLog("[SideRemoteInstaller] ✅ 已还原应用《%@》沙盒数据 (%d 个文件, fullContainer=%@)", bundleID, restoredCount, isFullContainer ? "YES" : "NO")
        return restoredCount
    }

    // MARK: - 端内一键挂载 JIT (通过 RemotePairing CDTunnel + debugserver 直接激活 CS_DEBUGGED)
    public func enableJIT(pid: pid_t = getpid(), pairing: PairingFile? = nil) async throws {
        // 1. 确保回环 VPN 与 CDTunnel 隧道就绪
        let pairingFile: PairingFile
        if let pairing {
            pairingFile = pairing
        } else if let saved = await MainActor.run(body: { AutoSignManager.shared.pairingFile }) {
            pairingFile = saved
        } else {
            throw fail("未找到本地配对文件 (PairingFile)，请先在证书设置中导入配对文件")
        }
        
        guard let connectFn = SideFFI.debugProxyConnectRsd,
              let freeProxyFn = SideFFI.debugProxyFree else {
            throw fail("底层 IDevice 框架中未找到 debug_proxy 调试服务符号")
        }
        
        NSLog("[SideRemoteInstaller] 🚀 正在连接 debugserver 调试代理服务...")
        let proxy = try connectSubServiceWithAutoHeal(pairing: pairingFile, serviceName: "debug_proxy") { adapter, handshake, outClient in
            connectFn(adapter, handshake, outClient)
        }
        defer { freeProxyFn(proxy) }
        
        NSLog("[SideRemoteInstaller] ✅ debugserver 代理连接成功，正在附加目标进程 (PID: %d)...", pid)

        let isSelfAttach = (pid == getpid())

        // 统一释放 Rust idevice 分配的 C 字符串（对齐 StikDebug，优先走 idevice_string_free 避免 allocator 错配）
        let freeIDeviceCString: (UnsafeMutablePointer<CChar>?) -> Void = { ptr in
            guard let ptr else { return }
            if let fn = SideFFI.ideviceStringFree {
                fn(ptr)
            } else {
                free(ptr)
            }
        }

        // 情形 A：非自身子进程（如 iOS 16–18 或非 TXM 硬件多任务子进程）— 走标准同步 GDB RSP 握手：
        // 先发送两次 ACK + QStartNoAckMode，再 vAttach 并严格确认（确保 CS_DEBUGGED=1 真正落位），最后确认 Detach (D) 返回 OK。
        if !isSelfAttach,
           let cmdNewFn = SideFFI.debugserverCommandNew,
           let sendCmdFn = SideFFI.debugProxySendCommand,
           let freeCmdFn = SideFFI.debugserverCommandFree {
            func sendSyncGDB(_ cmdStr: String) -> String? {
                guard let cmd = cmdStr.withCString({ cmdNewFn($0, nil, 0) }) else { return nil }
                defer { freeCmdFn(cmd) }
                var outResp: UnsafeMutablePointer<CChar>?
                let err = sendCmdFn(proxy, cmd, &outResp)
                if let err {
                    _ = self.ffiError(err, "GDB \(cmdStr) 失败")
                    freeIDeviceCString(outResp)
                    return nil
                }
                defer { freeIDeviceCString(outResp) }
                return outResp.map { String(cString: $0) } ?? ""
            }

            _ = Self.performStandardDebugHandshake(proxy: proxy, sendGDB: sendSyncGDB)
            let attachCmd = String(format: "vAttach;%x", pid)
            let attachResp = sendSyncGDB(attachCmd)
            guard Self.isConfirmedDebugAttach(attachResp) else {
                throw fail("debugserver 附加子进程未确认 (PID: \(pid), resp=\(attachResp ?? "<nil>"))")
            }
            var detachResp = sendSyncGDB("D")
            if detachResp != "OK" {
                NSLog("[SideRemoteInstaller] ⚠️ 子进程 Detach 未返回 OK (resp=%@)，重试一次 D...", detachResp ?? "<nil>")
                detachResp = sendSyncGDB("D")
            }
            guard detachResp == "OK" else {
                throw fail("debugserver 分离子进程未确认 (PID: \(pid), resp=\(detachResp ?? "<nil>"))")
            }
            NSLog("[SideRemoteInstaller] 🎉 子进程 JIT 同步附加并优雅分离完成 (pid=%d, CS_DEBUGGED=1)", pid)
            return
        }

        // 情形 B：自身进程（单开模式 pid == getpid()）— 非阻塞底层 Raw RSP 注入，杜绝自身 attach 死锁：
        // 先发送 QStartNoAckMode 关闭 ACK，再将 vAttach 与 D 连续打包一次性写入底层 socket 发送缓冲区，
        // debugserver 冻结自身后立即读到 D 恢复运行，0.05 秒内即可完成 attach+detach。
        let formatGdbPacket: (String) -> Data = { cmd in
            var sum: UInt8 = 0
            for byte in cmd.utf8 {
                sum = sum &+ byte
            }
            return Data(String(format: "$%@#%02x", cmd, sum).utf8)
        }

        if let sendRawFn = SideFFI.debugProxySendRaw {
            if let cmdNewFn = SideFFI.debugserverCommandNew,
               let sendCmdFn = SideFFI.debugProxySendCommand,
               let freeCmdFn = SideFFI.debugserverCommandFree {
                if let noAckCmd = "QStartNoAckMode".withCString({ cmdNewFn($0, nil, 0) }) {
                    defer { freeCmdFn(noAckCmd) }
                    var outResp: UnsafeMutablePointer<CChar>?
                    let err = sendCmdFn(proxy, noAckCmd, &outResp)
                    if err == nil, let outResp, String(cString: outResp).contains("OK") {
                        SideFFI.debugProxySetAckMode?(proxy, 0)
                    } else if let err {
                        _ = self.ffiError(err, "QStartNoAckMode")
                    }
                    freeIDeviceCString(outResp)
                }
            }

            var payload = Data()
            payload.append(formatGdbPacket(String(format: "vAttach;%x", pid)))
            // 同时兼容 NoAck 与默认 ACK 模式：NoAck 下 debugserver 会忽略 '+'，ACK 模式下 '+' 直接确认 vAttach 响应
            payload.append(Data("+".utf8))
            payload.append(formatGdbPacket("D"))

            let sendErr = payload.withUnsafeBytes { rawBuffer -> UnsafeMutablePointer<IdeviceFfiError>? in
                guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
                return sendRawFn(proxy, base, payload.count)
            }
            if let sendErr, let e = ffiError(sendErr, "debugserver Raw RSP 发送失败") {
                throw e
            }
            NSLog("[SideRemoteInstaller] ✅ 极速自附加 JIT 指令已非阻塞下发至 debugserver (pid=%d)", pid)
        } else if let cmdNewFn = SideFFI.debugserverCommandNew,
                  let sendCmdFn = SideFFI.debugProxySendCommand,
                  let freeCmdFn = SideFFI.debugserverCommandFree {
            let hexPidStr = String(format: "vAttach;%x", pid)
            if let cmd = hexPidStr.withCString({ cmdNewFn($0, nil, 0) }) {
                defer { freeCmdFn(cmd) }
                var outResponse: UnsafeMutablePointer<CChar>?
                if let err = sendCmdFn(proxy, cmd, &outResponse) {
                    freeIDeviceCString(outResponse)
                    if let e = ffiError(err, "vAttach 失败") {
                        throw e
                    }
                }
                freeIDeviceCString(outResponse)
            }
        }

        // 轮询等待内核完成 csops CS_DEBUGGED 置位（最多 400ms，成功即刻返回）
        for _ in 0..<16 {
            if LCMachOHelper.isJITEnabled() {
                NSLog("[SideRemoteInstaller] 🎉 恭喜！当前进程真 JIT 已激活 (pid=%d, CS_DEBUGGED=1)！", pid)
                return
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        NSLog("[SideRemoteInstaller] ⚠️ JIT 握手指令已下发但 CS_DEBUGGED 暂未置位 (pid=%d)", pid)
        throw fail("debugserver 握手已发送，但内核未置位 CS_DEBUGGED（请确认配对文件有效且本地 VPN/回环隧道正常）")
    }

    // MARK: - 内置 iOS 26+ TXM 协同调试器 (免 StikDebug，支持 brk #0xf00d / brk #0x68 / brk #0x69 协议)

    private static func isConfirmedDebugAttach(_ response: String?) -> Bool {
        guard let response, !response.isEmpty else { return false }
        if response == "OK" { return true }
        guard let kind = response.first, kind == "S" || kind == "T" else { return false }
        let signal = response.dropFirst().prefix(2)
        return signal.count == 2 && UInt8(signal, radix: 16) != nil
    }

    private static func performStandardDebugHandshake(
        proxy: OpaquePointer,
        sendGDB: (String) -> String?
    ) -> Bool {
        for _ in 0..<2 {
            if let ackErr = SideFFI.debugProxySendAck?(proxy) {
                SideFFI.ideviceErrorFree?(ackErr)
            }
        }
        if let ackResp = sendGDB("QStartNoAckMode"), ackResp.contains("OK") {
            SideFFI.debugProxySetAckMode?(proxy, 0)
            return true
        }
        return false
    }

    private enum PipelineBlessResult {
        case ok
        case gdbError(failedIndices: [Int])
        case transportError
    }

    private final class TXMDebugSessionFlag: @unchecked Sendable {
        private let proxyIOLock = NSLock()
        private let targetPID: pid_t
        private var _stopped = false
        private var _inContinueWait = false
        private var _interruptSent = false
        private var _proxy: OpaquePointer?
        private var _finished = false
        private let finishedSemaphore = DispatchSemaphore(value: 0)

        init(targetPID: pid_t) {
            self.targetPID = targetPID
        }

        var isStopped: Bool {
            proxyIOLock.lock()
            defer { proxyIOLock.unlock() }
            return _stopped
        }

        func attachProxy(_ proxy: OpaquePointer) {
            proxyIOLock.lock()
            _proxy = proxy
            proxyIOLock.unlock()
        }

        /// 原子检查停止标记并进入阻塞 continue/vCont 等待状态，防止与 stopTXMDebuggerSession 竞态漏发 0x03
        func enterContinueWaitIfNotStopped() -> Bool {
            proxyIOLock.lock()
            defer { proxyIOLock.unlock() }
            if _stopped { return false }
            _inContinueWait = true
            _interruptSent = false
            return true
        }

        func setInContinueWait(_ waiting: Bool) {
            proxyIOLock.lock()
            _inContinueWait = waiting
            if waiting {
                _interruptSent = false
            }
            proxyIOLock.unlock()
        }

        /// 仅在守护线程确实阻塞于 `c`/`vCont` 等待且目标进程仍存活时发送单字节 0x03 中断（不修改 _stopped）
        func sendInterruptByteIfWaiting() {
            proxyIOLock.lock()
            defer { proxyIOLock.unlock() }
            guard !_stopped, _inContinueWait, !_interruptSent,
                  let activeProxy = _proxy,
                  let sendRaw = SideFFI.debugProxySendRaw else {
                return
            }
            if targetPID > 0, Darwin.kill(targetPID, 0) != 0 {
                return
            }
            _interruptSent = true
            var breakByte: UInt8 = 0x03
            if let err = sendRaw(activeProxy, &breakByte, 1) {
                SideFFI.ideviceErrorFree?(err)
            }
        }

        /// 对齐 StikDebug：标记停止；若守护线程正阻塞在 continue 等待且目标仍存活，安全发送 0x03 唤醒其干净 Detach
        func markStoppedAndInterrupt() {
            proxyIOLock.lock()
            defer { proxyIOLock.unlock() }
            _stopped = true
            guard _inContinueWait, !_interruptSent,
                  let activeProxy = _proxy,
                  let sendRaw = SideFFI.debugProxySendRaw else {
                return
            }
            if targetPID > 0, Darwin.kill(targetPID, 0) != 0 {
                return
            }
            _interruptSent = true
            var breakByte: UInt8 = 0x03
            if let err = sendRaw(activeProxy, &breakByte, 1) {
                SideFFI.ideviceErrorFree?(err)
            }
        }

        /// 在 proxyIOLock 保护下置空并释放 proxy，确保并发 sendRaw 绝不触发 UAF，随后通知等待方结束
        func clearProxyAndFree(_ freeFn: ((OpaquePointer) -> Void)?) {
            proxyIOLock.lock()
            let proxyToFree = _proxy
            _proxy = nil
            _inContinueWait = false
            let alreadyFinished = _finished
            _finished = true
            if let proxyToFree, let freeFn {
                freeFn(proxyToFree)
            }
            proxyIOLock.unlock()
            if !alreadyFinished {
                finishedSemaphore.signal()
            }
        }

        func waitUntilFinished(timeout: TimeInterval = 0.5) {
            proxyIOLock.lock()
            let done = _finished
            proxyIOLock.unlock()
            if done { return }
            _ = finishedSemaphore.wait(timeout: .now() + timeout)
        }
    }

    private let txmSessionsLock = NSLock()
    private var activeTXMSessions: [pid_t: TXMDebugSessionFlag] = [:]
    private var runningTXMLoopCount: Int = 0
    private var retiredTXMTunnels: [(adapter: OpaquePointer, handshake: OpaquePointer, rsdHeartbeat: RSDDebugHeartbeatKeepAlive?)] = []

    /// 必须在持有 connectionLock 时调用：为 RemotePairing RSD 调试会话启动轻量化 Marco/Polo 心跳保活
    private func ensureTXMRSDHeartbeatLocked() {
        guard self.heartbeat == nil,
              self.rsdDebugHeartbeat == nil,
              let adapter = self.adapter,
              let handshake = self.handshake,
              let connectRsd = SideFFI.heartbeatConnectRsd else {
            return
        }
        var hbClient: OpaquePointer?
        if let err = ffiError(connectRsd(adapter, handshake, &hbClient), "heartbeat_connect_rsd failed") {
            NSLog("[TXMDebugger] ⚠️ RSD 调试心跳启动失败（不阻断会话）: %@", err.description)
            return
        }
        guard let hbClient else { return }
        self.rsdDebugHeartbeat = RSDDebugHeartbeatKeepAlive(client: hbClient)
        NSLog("[TXMDebugger] 💓 已为 RSD 调试通道启动 Marco/Polo 心跳保活")
    }

    private func ensureTXMRSDHeartbeat() {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        ensureTXMRSDHeartbeatLocked()
    }

    /// 判断当前是否存在活跃或收尾中的 TXM 调试会话（调用方可持有 connectionLock，保持 connectionLock -> txmSessionsLock 锁序）
    private func hasActiveTXMSession() -> Bool {
        txmSessionsLock.withLock {
            !activeTXMSessions.isEmpty || runningTXMLoopCount > 0
        }
    }

    /// disconnect() 调用（持有 connectionLock）：若存在活跃或收尾中的 TXM 调试会话，暂留旧隧道句柄与心跳至彻底退出后再释放
    private func retainTunnelIfTXMActive(
        adapter: OpaquePointer?,
        handshake: OpaquePointer?,
        rsdHeartbeat: RSDDebugHeartbeatKeepAlive?
    ) -> Bool {
        txmSessionsLock.lock()
        defer { txmSessionsLock.unlock() }
        guard !activeTXMSessions.isEmpty || runningTXMLoopCount > 0 else { return false }
        if let adapter, let handshake {
            retiredTXMTunnels.append((adapter: adapter, handshake: handshake, rsdHeartbeat: rsdHeartbeat))
            NSLog("[TXMDebugger] 🛡️ 检测到活跃 TXM 会话 (active=%d, loops=%d)，暂留旧隧道句柄防踢断",
                  activeTXMSessions.count, runningTXMLoopCount)
        }
        return true
    }

    private func drainRetiredTXMTunnelsIfIdle() {
        var toFree: [(adapter: OpaquePointer, handshake: OpaquePointer, rsdHeartbeat: RSDDebugHeartbeatKeepAlive?)] = []
        txmSessionsLock.lock()
        if activeTXMSessions.isEmpty && runningTXMLoopCount == 0 && !retiredTXMTunnels.isEmpty {
            toFree = retiredTXMTunnels
            retiredTXMTunnels.removeAll()
        }
        txmSessionsLock.unlock()

        for item in toFree {
            item.rsdHeartbeat?.stop()
            SideFFI.rsdHandshakeFree(item.handshake)
            SideFFI.adapterFree(item.adapter)
        }
        if !toFree.isEmpty {
            NSLog("[TXMDebugger] 🧹 所有 TXM 会话已结束，已安全释放 %d 条暂留隧道", toFree.count)
        }
    }

    /// 在不持有 txmSessionsLock 的前提下调用：所有 TXM 会话空闲后停止活跃 RSD 心跳，保持 connectionLock -> txmSessionsLock 锁序
    private func stopActiveRSDHeartbeatIfTXMIdle() {
        connectionLock.lock()
        let allIdle = txmSessionsLock.withLock {
            activeTXMSessions.isEmpty && runningTXMLoopCount == 0
        }
        let activeHB: RSDDebugHeartbeatKeepAlive?
        if allIdle {
            activeHB = self.rsdDebugHeartbeat
            self.rsdDebugHeartbeat = nil
        } else {
            activeHB = nil
        }
        connectionLock.unlock()
        activeHB?.stop()
    }

    public func stopTXMDebuggerSession(pid: pid_t) {
        txmSessionsLock.lock()
        let flag = activeTXMSessions.removeValue(forKey: pid)
        txmSessionsLock.unlock()
        flag?.markStoppedAndInterrupt()
    }

    public func isTXMDebuggerSessionActive(pid: pid_t) -> Bool {
        txmSessionsLock.withLock {
            guard let flag = activeTXMSessions[pid] else { return false }
            return !flag.isStopped
        }
    }

    /// 启动面向 iOS 26+ TXM 多任务子进程的常驻内置调试器：
    /// 1) 连接 debug_proxy 并 attach 目标子进程 PID（支持 RSD 心跳保活与严格 Attach 校验）；
    /// 2) 响应 `brk #0xf00d` (Universal TXM 协议 x16=0/1/2)、`brk #0x68` (动态脚本)、`brk #0x69` (兼容旧版 RX 区域与探测断点)；
    /// 3) 优先从 Stop-Reply 中零往返提取寄存器，对大型池高频信号期采用滑动爆发窗口 + `vCont;S` 安全干净 Detach。
    public func startTXMDebuggerSession(pid: pid_t, pairing: PairingFile? = nil) async throws {
        guard pid > 0, pid != getpid() else {
            throw fail("TXM 内置调试器仅支持附加独立子进程 (pid=\(pid))")
        }

        let pairingFile: PairingFile
        if let pairing {
            pairingFile = pairing
        } else if let saved = await MainActor.run(body: { AutoSignManager.shared.pairingFile }) {
            pairingFile = saved
        } else {
            throw fail("未找到本地配对文件 (PairingFile)，请先在证书设置中导入配对文件")
        }

        guard let connectFn = SideFFI.debugProxyConnectRsd,
              let freeProxyFn = SideFFI.debugProxyFree,
              let cmdNewFn = SideFFI.debugserverCommandNew,
              let cmdFreeFn = SideFFI.debugserverCommandFree,
              let sendCmdFn = SideFFI.debugProxySendCommand else {
            throw fail("底层 IDevice 框架缺少 debug_proxy 调试器完整符号")
        }

        // 停止同一 PID 的旧会话（若存在），发送 0x03 并等待其干净 Detach，避免重复 vAttach 冲突
        let previousFlag: TXMDebugSessionFlag? = txmSessionsLock.withLock {
            activeTXMSessions.removeValue(forKey: pid)
        }
        if let previousFlag {
            previousFlag.markStoppedAndInterrupt()
            previousFlag.waitUntilFinished(timeout: 0.5)
        }
        let sessionFlag = TXMDebugSessionFlag(targetPID: pid)
        txmSessionsLock.withLock { activeTXMSessions[pid] = sessionFlag }

        NSLog("[TXMDebugger] 🚀 正在为多任务子进程 (PID: %d) 启动内置 TXM 调试器...", pid)
        let proxy: OpaquePointer
        do {
            proxy = try connectSubServiceWithAutoHeal(pairing: pairingFile, serviceName: "debug_proxy") { adapter, handshake, outClient in
                connectFn(adapter, handshake, outClient)
            }
        } catch {
            sessionFlag.clearProxyAndFree(nil)
            txmSessionsLock.withLock {
                if activeTXMSessions[pid] === sessionFlag {
                    activeTXMSessions.removeValue(forKey: pid)
                }
            }
            drainRetiredTXMTunnelsIfIdle()
            stopActiveRSDHeartbeatIfTXMIdle()
            throw error
        }
        sessionFlag.attachProxy(proxy)

        @Sendable func freeIDeviceCString(_ ptr: UnsafeMutablePointer<CChar>?) {
            guard let ptr else { return }
            if let fn = SideFFI.ideviceStringFree {
                fn(ptr)
            } else {
                free(ptr)
            }
        }

        // GDB RSP 命令发送封装（返回响应字符串，使用 idevice_string_free 严格释放 Rust FFI 内存）
        @Sendable func sendGDB(_ cmdStr: String) -> String? {
            guard let cmd = cmdStr.withCString({ cmdNewFn($0, nil, 0) }) else { return nil }
            defer { cmdFreeFn(cmd) }
            var outResp: UnsafeMutablePointer<CChar>?
            let err = sendCmdFn(proxy, cmd, &outResp)
            if let err {
                _ = self.ffiError(err, "GDB command failed")
                freeIDeviceCString(outResp)
                return nil
            }
            defer { freeIDeviceCString(outResp) }
            guard let outResp else { return "" }
            return String(cString: outResp)
        }

        // 1. 标准 debug_proxy 握手（连续两次 ACK + QStartNoAckMode + 关闭本地 ACK）
        let t0 = CFAbsoluteTimeGetCurrent()
        let isNoAckMode = Self.performStandardDebugHandshake(proxy: proxy, sendGDB: sendGDB)
        let t1 = CFAbsoluteTimeGetCurrent()

        // 2. 附加目标子进程 PID（置位 CS_DEBUGGED=1 并严格确认响应为 OK / Txx / Sxx）
        let attachCmd = String(format: "vAttach;%x", pid)
        let attachResp = sendGDB(attachCmd)
        let t2 = CFAbsoluteTimeGetCurrent()
        guard Self.isConfirmedDebugAttach(attachResp) else {
            sessionFlag.clearProxyAndFree(freeProxyFn)
            txmSessionsLock.withLock {
                if activeTXMSessions[pid] === sessionFlag {
                    activeTXMSessions.removeValue(forKey: pid)
                }
            }
            drainRetiredTXMTunnelsIfIdle()
            stopActiveRSDHeartbeatIfTXMIdle()
            throw fail("TXM 调试器附加子进程未确认 (PID: \(pid), resp=\(attachResp ?? "<nil>"))")
        }
        NSLog("[TXMDebugger] ✅ 已成功附加子进程 (PID: %d)，启动 TXM brk #0xf00d / #0x68 / #0x69 常驻守护循环...", pid)

        // 尝试开启 QPassSignals：让 SIGPIPE/SIGALRM/SIGURG/SIGCHLD/SIGIO/SIGXCPU/SIGXFSZ/SIGVTALRM/SIGPROF/SIGWINCH/SIGINFO/SIGUSR1/SIGUSR2
        // 直接交由内核投递给客态，避免频繁停住全部线程经过调试器往返。
        let passResp = sendGDB("QPassSignals:0d;0e;10;14;17;18;19;1a;1b;1c;1d;1e;1f")
        let t3 = CFAbsoluteTimeGetCurrent()
        if let passResp, passResp.contains("OK") {
            NSLog("[TXMDebugger] ⚡️ debugserver 已启用 QPassSignals 高频信号直通")
        }
        let hMs = Int((t1 - t0) * 1000)
        let aMs = Int((t2 - t1) * 1000)
        let pMs = Int((t3 - t2) * 1000)
        if diagnosticLogSink != nil || (hMs + aMs + pMs) > 250 {
            emitDiag("debug_proxy timings: handshake=\(hMs)ms attach=\(aMs)ms passSig=\(pMs)ms")
        }

        // 辅助：64位小端 16 进制编解码（LLDB AArch64 寄存器协议格式）
        @Sendable func decodeLE64(_ hex: String) -> UInt64? {
            let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 16 else { return nil }
            var value: UInt64 = 0
            let chars = Array(clean.prefix(16))
            for byteIdx in 0..<8 {
                let s = String(chars[byteIdx * 2 ... byteIdx * 2 + 1])
                guard let b = UInt64(s, radix: 16) else { return nil }
                value |= (b << UInt64(byteIdx * 8))
            }
            return value
        }

        @Sendable func encodeLE64(_ value: UInt64) -> String {
            var out = ""
            out.reserveCapacity(16)
            for byteIdx in 0..<8 {
                let b = UInt8((value >> UInt64(byteIdx * 8)) & 0xff)
                out += String(format: "%02x", b)
            }
            return out
        }

        @Sendable func decodeLE32(_ hex: String) -> UInt32? {
            let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 8 else { return nil }
            var value: UInt32 = 0
            let chars = Array(clean.prefix(8))
            for byteIdx in 0..<4 {
                let s = String(chars[byteIdx * 2 ... byteIdx * 2 + 1])
                guard let b = UInt32(s, radix: 16) else { return nil }
                value |= (b << UInt32(byteIdx * 8))
            }
            return value
        }

        @Sendable func extractThreadID(from stopReply: String) -> String? {
            if let range = stopReply.range(of: "thread:") {
                let rest = stopReply[range.upperBound...]
                if let semi = rest.firstIndex(of: ";") {
                    let tid = String(rest[..<semi])
                    if !tid.isEmpty { return tid }
                }
            }
            return nil
        }

        @Sendable func extractThreadSuffix(from stopReply: String) -> String {
            if let tid = extractThreadID(from: stopReply) {
                return ";thread:\(tid);"
            }
            return ""
        }

        /// 零 RTT 寄存器提取：优先直接解析 Stop-Reply 中附带的 `;00:` / `;01:` / `;10:` / `;20:` 小端寄存器值
        @Sendable func extractExpeditedRegister(_ regKey: String, from stopReply: String) -> UInt64? {
            let needle = ";\(regKey):"
            guard let range = stopReply.range(of: needle) else { return nil }
            let rest = stopReply[range.upperBound...]
            let slice = rest.firstIndex(of: ";").map { rest[..<$0] } ?? rest
            return decodeLE64(String(slice))
        }

        let noAckEnabled = isNoAckMode
        let sendRawFn = SideFFI.debugProxySendRaw
        let readRespFn = SideFFI.debugProxyReadResponse
        let readRawFn = SideFFI.debugProxyRead

        /// 流水线批量发送 `$M<pageAddr>,1:69#<cc>` 并严格回收全部 `pageCount` 帧回复：
        /// 对齐 StikDebug JSDebugSupport（每批 128 页）；遇到 GDB `E` 错误帧时记录页索引并继续读完剩余帧，
        /// 杜绝半截退出导致后续 GDB-RSP 帧流错位失步。
        @Sendable func sendPipelinedBlessBatch(
            startAddr: UInt64,
            pageCount: Int,
            txBuf: inout [UInt8]
        ) -> PipelineBlessResult {
            guard let sendRawFn, (readRespFn != nil || readRawFn != nil), pageCount > 0 else {
                return .transportError
            }
            let hexDigits: [UInt8] = [
                0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
                0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66
            ]

            txBuf.removeAll(keepingCapacity: true)
            for idx in 0..<pageCount {
                let pageAddr = startAddr &+ UInt64(idx) &* 0x4000
                let payload = String(format: "M%llx,1:69", pageAddr)
                var csum: UInt8 = 0
                txBuf.append(0x24) // '$'
                for b in payload.utf8 {
                    csum = csum &+ b
                    txBuf.append(b)
                }
                txBuf.append(0x23) // '#'
                txBuf.append(hexDigits[Int((csum >> 4) & 0x0F)])
                txBuf.append(hexDigits[Int(csum & 0x0F)])
            }

            let sendErr = txBuf.withUnsafeBufferPointer { ptr -> UnsafeMutablePointer<IdeviceFfiError>? in
                sendRawFn(proxy, ptr.baseAddress, ptr.count)
            }
            if let sendErr {
                _ = self.ffiError(sendErr, "TXM pipelined M sendRaw failed")
                return .transportError
            }

            if let readRespFn {
                var failedIndices: [Int] = []
                for idx in 0..<pageCount {
                    var outResp: UnsafeMutablePointer<CChar>?
                    let readErr = readRespFn(proxy, &outResp)
                    let respText = outResp.map { String(cString: $0) }
                    freeIDeviceCString(outResp)
                    if let readErr {
                        _ = self.ffiError(readErr, "TXM pipelined M readResponse failed")
                        return .transportError
                    }
                    if let respText {
                        if respText.hasPrefix("E") || respText.isEmpty {
                            failedIndices.append(idx)
                        }
                    } else {
                        failedIndices.append(idx)
                    }
                }
                if !failedIndices.isEmpty {
                    NSLog("[TXMDebugger] ⚠️ 流水线祝福本批有 %d/%d 页返回错误帧，将针对性单页重试", failedIndices.count, pageCount)
                    return .gdbError(failedIndices: failedIndices)
                }
                return .ok
            }

            guard let readRawFn else { return .transportError }
            var state = 0
            var completed = 0
            while completed < pageCount {
                let rem = pageCount - completed
                let minBytes: UInt
                switch state {
                case 0: minBytes = UInt(rem * 4)
                case 1: minBytes = UInt(3 + (rem - 1) * 4)
                case 2: minBytes = UInt(2 + (rem - 1) * 4)
                default: minBytes = UInt(1 + (rem - 1) * 4)
                }

                var outResp: UnsafeMutablePointer<CChar>?
                let readErr = readRawFn(proxy, max(minBytes, 1), &outResp)
                if let readErr {
                    _ = self.ffiError(readErr, "TXM pipelined M read failed")
                    freeIDeviceCString(outResp)
                    return .transportError
                }
                guard let outResp else { return .transportError }
                defer { freeIDeviceCString(outResp) }

                let chunk = String(cString: outResp)
                if chunk.isEmpty { return .transportError }
                for b in chunk.utf8 {
                    switch state {
                    case 0:
                        if b == 0x24 { state = 1 }
                    case 1:
                        if b == 0x23 { state = 2 }
                    case 2:
                        state = 3
                    default:
                        state = 0
                        completed += 1
                    }
                }
            }
            return .ok
        }

        @Sendable func blessTXMRegion(addr: UInt64, length: UInt64) -> UInt64 {
            if addr == 0 && length == 0 {
                return 0
            }
            if addr != 0 && length == 0 {
                return addr
            }

            let pageSize: UInt64 = 0x4000
            let isFreshAlloc = (addr == 0)
            var targetAddr = addr
            let startTime = CFAbsoluteTimeGetCurrent()

            if isFreshAlloc {
                let alignedLen = ((max(length, pageSize) + pageSize - 1) / pageSize) * pageSize
                let allocCmd = String(format: "_M%llx,rx", alignedLen)
                if let resp = sendGDB(allocCmd), !resp.isEmpty, !resp.hasPrefix("E"),
                   let allocated = UInt64(resp.trimmingCharacters(in: .whitespacesAndNewlines), radix: 16),
                   allocated != 0 {
                    targetAddr = allocated
                    NSLog("[TXMDebugger] 🧩 _M 分配 TXM RX 区域成功: addr=0x%llx, len=0x%llx", targetAddr, alignedLen)
                } else {
                    NSLog("[TXMDebugger] ⚠️ _M 分配 TXM RX 区域失败 (len=0x%llx)", alignedLen)
                    return 0
                }
            }

            let startPage = targetAddr & ~(pageSize - 1)
            let endByte = targetAddr &+ max(length, 1) &- 1
            let endPage = endByte & ~(pageSize - 1)
            let totalPages = Int(((endPage - startPage) / pageSize) + 1)

            // iOS 26/27 TXM 按 16 KiB (0x4000) 物理页逐页授权可执行权
            if isFreshAlloc || totalPages > 64 {
                var pageIdx = 0
                if noAckEnabled && sendRawFn != nil && (readRespFn != nil || readRawFn != nil) {
                    let batchSize = 128
                    var txBuf = [UInt8]()
                    txBuf.reserveCapacity(batchSize * 24)
                    var transportAborted = false

                    while pageIdx < totalPages {
                        if sessionFlag.isStopped {
                            NSLog("[TXMDebugger] ⏹️ 会话已停止，中止剩余 TXM 祝福 (%d/%d 页)", pageIdx, totalPages)
                            return 0
                        }
                        let count = min(batchSize, totalPages - pageIdx)
                        let batchAddr = startPage &+ UInt64(pageIdx) &* pageSize
                        switch sendPipelinedBlessBatch(startAddr: batchAddr, pageCount: count, txBuf: &txBuf) {
                        case .ok:
                            pageIdx += count
                        case .gdbError(let failedIndices):
                            for relIdx in failedIndices {
                                if sessionFlag.isStopped { return 0 }
                                let retryAddr = batchAddr &+ UInt64(relIdx) &* pageSize
                                if sendGDB(String(format: "M%llx,1:69", retryAddr)) == nil {
                                    transportAborted = true
                                    break
                                }
                            }
                            if transportAborted { return 0 }
                            pageIdx += count
                        case .transportError:
                            NSLog("[TXMDebugger] ❌ 流水线祝福底层连接中断 (%d/%d 页)，中止重试", pageIdx, totalPages)
                            return 0
                        }
                    }

                    let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                    NSLog("[TXMDebugger] ✅ TXM 全区域流水线祝福完成 (batch=%d, %d 页, %.1f ms)", batchSize, totalPages, elapsedMs)
                    return targetAddr
                }

                // 兜底：无 NoAck 或缺少 Raw 符号时逐 16 KiB 页发送 M<page>,1:69
                while pageIdx < totalPages {
                    if sessionFlag.isStopped { return 0 }
                    let pageAddr = startPage &+ UInt64(pageIdx) &* pageSize
                    if sendGDB(String(format: "M%llx,1:69", pageAddr)) == nil {
                        return 0
                    }
                    pageIdx += 1
                }
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                NSLog("[TXMDebugger] ✅ TXM 全区域逐页祝福完成 (M-page, %d 页, %.1f ms)", totalPages, elapsedMs)
            } else {
                // 小规模已有区域（addr != 0 且 <= 64 页）：逐 16 KiB 页无损祝福（读取原字节 -> 写入 0x69 触发 TXM 授权 -> 还原原字节）
                for pageIdx in 0..<totalPages {
                    if sessionFlag.isStopped { return 0 }
                    let pageAddr = startPage &+ UInt64(pageIdx) &* pageSize
                    let origByte = sendGDB(String(format: "m%llx,1", pageAddr))?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if sendGDB(String(format: "M%llx,1:69", pageAddr)) == nil {
                        return 0
                    }
                    if let orig = origByte, orig.count == 2, !orig.hasPrefix("E"), orig.lowercased() != "69" {
                        _ = sendGDB(String(format: "M%llx,1:%@", pageAddr, orig))
                    }
                }
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                NSLog("[TXMDebugger] ✅ TXM 已有区域无损逐页祝福完成 (%d 页, %.1f ms)", totalPages, elapsedMs)
            }

            return targetAddr
        }

        // 在正式派发循环前递增 runningTXMLoopCount，确保旧隧道和 proxy 生命周期被严格保护
        txmSessionsLock.withLock {
            runningTXMLoopCount += 1
        }

        // 3. 在独立后台守护线程持续运行调试事件循环（不阻塞主线程，子进程退出或主动停止即干净 Detach 并释放）
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                sessionFlag.clearProxyAndFree(freeProxyFn)
                if let self {
                    self.txmSessionsLock.withLock {
                        if self.activeTXMSessions[pid] === sessionFlag {
                            self.activeTXMSessions.removeValue(forKey: pid)
                        }
                        self.runningTXMLoopCount = max(0, self.runningTXMLoopCount - 1)
                    }
                    self.drainRetiredTXMTunnelsIfIdle()
                    self.stopActiveRSDHeartbeatIfTXMIdle()
                }
                NSLog("[TXMDebugger] ⏹️ 内置 TXM 调试器会话已结束 (PID: %d)", pid)
            }

            // 若在 vAttach 期间已收到 stopTXMDebuggerSession，直接优雅 Detach 后退出，防止子进程永久停在 SIGSTOP
            if sessionFlag.isStopped {
                _ = sendGDB("D")
                return
            }

            var nextResumeCmd = "c"
            var lastFaultKey = ""
            var repeatedFaultCount = 0
            var lastUnknownBrkPC: UInt64 = 0
            var repeatedUnknownBrkCount = 0
            var lastLargeTXMAllocTime: CFAbsoluteTime = 0
            var recentRuntimeSignalTimestamps: [CFAbsoluteTime] = []
            var pendingAutoDetachViaStep = false
            var pendingAutoDetachViaInterrupt = false
            var lastAutoDetachInterruptTime: CFAbsoluteTime = 0
            var lastStepSigHex = ""
            var lastStepTID: String? = nil
            var continuesWithSignal = true
            var lazyScriptRuntime: TXMLazyScriptRuntime? = nil

            func makeScriptRuntimeIfNeeded() -> TXMLazyScriptRuntime {
                if let existing = lazyScriptRuntime {
                    return existing
                }
                let rt = TXMLazyScriptRuntime(
                    pid: pid,
                    hasTXM: ProcessInfo.processInfo.gnoixHasTXM,
                    sendGDB: sendGDB,
                    blessRegion: blessTXMRegion
                )
                lazyScriptRuntime = rt
                return rt
            }

            while true {
                guard sessionFlag.enterContinueWaitIfNotStopped() else {
                    _ = sendGDB("D")
                    NSLog("[TXMDebugger] 🔌 会话已标记停止，干净 Detach 子进程 (PID: %d)", pid)
                    break
                }
                let replyOpt = sendGDB(nextResumeCmd)
                sessionFlag.setInContinueWait(false)
                let currentResumeCmd = nextResumeCmd
                nextResumeCmd = "c"

                guard let reply = replyOpt, !reply.isEmpty else {
                    break
                }

                // 若是被 stopTXMDebuggerSession 唤醒，主动发 D 干净脱离后再退出
                if sessionFlag.isStopped {
                    if !reply.hasPrefix("W") && !reply.hasPrefix("X") {
                        _ = sendGDB("D")
                        NSLog("[TXMDebugger] 🔌 收到主动停止指令，已干净 Detach 子进程 (PID: %d)", pid)
                    }
                    break
                }

                // 子进程退出或终止 (Wxx / Xxx)
                if reply.hasPrefix("W") || reply.hasPrefix("X") {
                    NSLog("[TXMDebugger] 子进程已退出 (PID: %d, reply=%@)", pid, reply)
                    break
                }

                if reply.hasPrefix("E") {
                    if pendingAutoDetachViaStep, currentResumeCmd.hasPrefix("vCont;S") {
                        // 设备端不支持单步带信号时平滑降级为 vCont;C + 0x03 安全空窗 Detach
                        pendingAutoDetachViaStep = false
                        pendingAutoDetachViaInterrupt = true
                        let fallbackResume = lastStepTID.map { "vCont;C\(lastStepSigHex):\($0);c" } ?? ("C" + lastStepSigHex)
                        nextResumeCmd = fallbackResume
                        let now = CFAbsoluteTimeGetCurrent()
                        if (now - lastAutoDetachInterruptTime) >= 0.25 {
                            lastAutoDetachInterruptTime = now
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                                sessionFlag.sendInterruptByteIfWaiting()
                            }
                        }
                        continue
                    }
                    break
                }

                // 解析 T<AA> / S<AA> 信号编号（例如 05=SIGTRAP, 0b=SIGSEGV, 0a=SIGBUS, 1e=SIGUSR1, 0e=SIGALRM）
                var sigHex = ""
                if (reply.hasPrefix("T") || reply.hasPrefix("S")), reply.count >= 3 {
                    let sIdx = reply.index(reply.startIndex, offsetBy: 1)
                    let eIdx = reply.index(reply.startIndex, offsetBy: 3)
                    sigHex = String(reply[sIdx..<eIdx]).lowercased()
                }

                // 非 SIGTRAP (05) 信号：
                // QEMU TCG 自修改代码页保护、Unity BoehmGC 线程同步及 Android ART 空指针检查高度依赖客态 sigaction 处理器！
                // 必须使用 `vCont;C<sig>:<tid>;c` 将信号精准投递给触发线程并恢复所有其他线程。
                if sigHex != "05" {
                    if sigHex == "11" || sigHex == "02" || sigHex.isEmpty {
                        // SIGSTOP (11) / SIGINT (02) 为调试器自身 0x03 中断，无任何待投递的客态业务信号
                        if pendingAutoDetachViaInterrupt || pendingAutoDetachViaStep {
                            _ = sendGDB("D")
                            NSLog("[TXMDebugger] 🚀 大型 TXM 区域已就绪且子进程进入高频运行信号期，已在安全空窗期自动干净 Detach (PID: %d)", pid)
                            break
                        }
                        nextResumeCmd = "c"
                        continue
                    }

                    let tid = extractThreadID(from: reply)
                    let resumeWithSignal = tid.map { "vCont;C\(sigHex):\($0);c" } ?? ("C" + sigHex)

                    let crashOrFaultSignals: Set<String> = ["04", "06", "0a", "0b"]
                    if !crashOrFaultSignals.contains(sigHex) {
                        // 大型 TXM 池就绪 2 秒后，在 1.0 秒滑动爆发窗口内累计 >= 8 次运行时信号才判定进入高频运行期
                        let now = CFAbsoluteTimeGetCurrent()
                        if lastLargeTXMAllocTime > 0, (now - lastLargeTXMAllocTime) > 2.0 {
                            recentRuntimeSignalTimestamps.append(now)
                            recentRuntimeSignalTimestamps.removeAll { (now - $0) > 1.0 }
                            if recentRuntimeSignalTimestamps.count >= 8 {
                                if let tid {
                                    // 优先使用 vCont;S<sig>:<tid> 单步投递当前信号后在 T05 同线程干净 Detach，零跨线程 0x03 竞争
                                    pendingAutoDetachViaStep = true
                                    lastStepSigHex = sigHex
                                    lastStepTID = tid
                                    nextResumeCmd = "vCont;S\(sigHex):\(tid)"
                                    continue
                                } else {
                                    pendingAutoDetachViaInterrupt = true
                                    if (now - lastAutoDetachInterruptTime) >= 0.25 {
                                        lastAutoDetachInterruptTime = now
                                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                                            sessionFlag.sendInterruptByteIfWaiting()
                                        }
                                    }
                                }
                            }
                        }
                        nextResumeCmd = resumeWithSignal
                        continue
                    }

                    let threadSuffix = tid.map { ";thread:\($0);" } ?? ""
                    let faultPC = extractExpeditedRegister("20", from: reply)
                        ?? sendGDB("p20" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    let faultKey = "\(sigHex)@\(threadSuffix):\(String(format: "%llx", faultPC))"
                    if faultKey == lastFaultKey {
                        repeatedFaultCount += 1
                    } else {
                        lastFaultKey = faultKey
                        repeatedFaultCount = 1
                    }

                    if repeatedFaultCount == 1 || repeatedFaultCount == 16 {
                        NSLog("[TXMDebugger] 📡 透传子进程信号 %@ (PID: %d, pc=0x%llx, count=%d, reply=%@)",
                              resumeWithSignal, pid, faultPC, repeatedFaultCount, String(reply.prefix(64)))
                    }
                    if repeatedFaultCount > 24 && (sigHex == "0b" || sigHex == "0a" || sigHex == "04" || sigHex == "06") {
                        NSLog("[TXMDebugger] ❌ 子进程在 pc=0x%llx 处连续触发不可恢复致命信号 0x%@ (%d 次)，安全脱离调试会话",
                              faultPC, sigHex, repeatedFaultCount)
                        _ = sendGDB("D")
                        break
                    }

                    nextResumeCmd = resumeWithSignal
                    continue
                }

                repeatedFaultCount = 0
                lastFaultKey = ""
                pendingAutoDetachViaInterrupt = false

                let tid = extractThreadID(from: reply)
                let threadSuffix = tid.map { ";thread:\($0);" } ?? ""
                let pcValue = extractExpeditedRegister("20", from: reply)
                    ?? sendGDB("p20" + threadSuffix).flatMap(decodeLE64)
                guard let pc = pcValue, pc > 0 else {
                    pendingAutoDetachViaStep = false
                    continue
                }

                // 读取当前 PC 处 4 字节 ARM64 指令，识别是否为 TXM 协同断点
                guard let insnHex = sendGDB(String(format: "m%llx,4", pc)),
                      let insn = decodeLE32(insnHex) else {
                    if pendingAutoDetachViaStep {
                        _ = sendGDB("D")
                        NSLog("[TXMDebugger] 🚀 大型 TXM 区域已就绪且子进程进入高频运行信号期，已在单步安全空窗期自动干净 Detach (PID: %d)", pid)
                        break
                    }
                    continue
                }

                let isBrkInsn = (insn & 0xffe0001f) == 0xd4200000
                if pendingAutoDetachViaStep {
                    pendingAutoDetachViaStep = false
                    if !isBrkInsn {
                        _ = sendGDB("D")
                        NSLog("[TXMDebugger] 🚀 大型 TXM 区域已就绪且子进程进入高频运行信号期，已在单步安全空窗期自动干净 Detach (PID: %d)", pid)
                        break
                    }
                }

                // 任意 brk 到达均刷新信号爆发统计
                if isBrkInsn {
                    recentRuntimeSignalTimestamps.removeAll(keepingCapacity: true)
                }

                // ARM64 brk #imm16 编码: 0xd4200000 | (imm16 << 5)
                // brk #0xf00d -> 0xd43e01a0 ; brk #0x68 -> 0xd4200d00 ; brk #0x69 -> 0xd4200d20
                if insn == 0xd43e01a0 {
                    let x16 = extractExpeditedRegister("10", from: reply)
                        ?? sendGDB("p10" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    if x16 == 0 {
                        // JIT26Detach: 跳过 brk 指令并干净 Detach
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        _ = sendGDB("D")
                        NSLog("[TXMDebugger] 🔌 收到子进程 JIT26Detach (x16=0)，已安全断开调试器 (PID: %d)", pid)
                        break
                    } else if x16 == 1 {
                        // JIT26PrepareRegion: x0=address, x1=length
                        let reqAddr = extractExpeditedRegister("00", from: reply)
                            ?? sendGDB("p0" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        let reqLen = extractExpeditedRegister("01", from: reply)
                            ?? sendGDB("p1" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        let resultAddr = blessTXMRegion(addr: reqAddr, length: reqLen)
                        if sessionFlag.isStopped {
                            _ = sendGDB("D")
                            NSLog("[TXMDebugger] 🔌 祝福过程收到停止信号，已干净 Detach 子进程 (PID: %d)", pid)
                            break
                        }
                        _ = sendGDB("P0=" + encodeLE64(resultAddr) + threadSuffix)
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        if reqAddr == 0 && reqLen >= (256 * 1024 * 1024) && resultAddr != 0 {
                            lastLargeTXMAllocTime = CFAbsoluteTimeGetCurrent()
                            recentRuntimeSignalTimestamps.removeAll(keepingCapacity: true)
                        }
                        NSLog("[TXMDebugger] ⚡️ 已响应 brk #0xf00d (x16=1): req=0x%llx len=0x%llx -> res=0x%llx", reqAddr, reqLen, resultAddr)
                    } else if x16 == 2 {
                        // BreakSendJITScript: x0=scriptPtr, x1=scriptLen
                        let reqAddr = extractExpeditedRegister("00", from: reply)
                            ?? sendGDB("p0" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        let reqLen = extractExpeditedRegister("01", from: reply)
                            ?? sendGDB("p1" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        let rt = makeScriptRuntimeIfNeeded()
                        let outcome = rt.executeScriptAt(
                            address: reqAddr,
                            length: reqLen,
                            tid: tid ?? "",
                            pc: pc,
                            x0: reqAddr,
                            x1: reqLen,
                            x16: x16
                        )
                        continuesWithSignal = outcome.continuesWithSignal
                        if outcome.detached {
                            NSLog("[TXMDebugger] 🔌 动态 JS 脚本触发 Detach (PID: %d)", pid)
                            break
                        }
                    } else if let rt = lazyScriptRuntime, rt.hasCommand(x16) {
                        let reqAddr = extractExpeditedRegister("00", from: reply)
                            ?? sendGDB("p0" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        let reqLen = extractExpeditedRegister("01", from: reply)
                            ?? sendGDB("p1" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        let outcome = rt.dispatchHandler(
                            isLegacy: false,
                            code: x16,
                            stopReply: reply,
                            tid: tid ?? "",
                            pc: pc,
                            x0: reqAddr,
                            x1: reqLen,
                            x16: x16
                        )
                        continuesWithSignal = outcome.continuesWithSignal
                        if outcome.detached {
                            NSLog("[TXMDebugger] 🔌 自定义 JS 指令 x16=0x%llx 触发 Detach (PID: %d)", x16, pid)
                            break
                        }
                    } else {
                        // 其他未知指令码：安全跳过 brk 避免子进程死锁
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                    }
                } else if insn == 0xd4200d00 {
                    // brk #0x68: 等价于 BreakSendJITScript
                    let reqAddr = extractExpeditedRegister("00", from: reply)
                        ?? sendGDB("p0" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    let reqLen = extractExpeditedRegister("01", from: reply)
                        ?? sendGDB("p1" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    let x16 = extractExpeditedRegister("10", from: reply)
                        ?? sendGDB("p10" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                    let rt = makeScriptRuntimeIfNeeded()
                    let outcome = rt.executeScriptAt(
                        address: reqAddr,
                        length: reqLen,
                        tid: tid ?? "",
                        pc: pc,
                        x0: reqAddr,
                        x1: reqLen,
                        x16: x16
                    )
                    continuesWithSignal = outcome.continuesWithSignal
                    if outcome.detached {
                        NSLog("[TXMDebugger] 🔌 brk #0x68 动态脚本触发 Detach (PID: %d)", pid)
                        break
                    }
                } else if insn == 0xd4200d20 {
                    // brk #0x69: 若脚本注册了 legacyCommands[0x69] 则优先执行；
                    // 否则智能区分老式 RX 区域请求（如 MeloNX/旧版模拟器）与纯探测断点。
                    let reqAddr = extractExpeditedRegister("00", from: reply)
                        ?? sendGDB("p0" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    let reqLen = extractExpeditedRegister("01", from: reply)
                        ?? sendGDB("p1" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    if let rt = lazyScriptRuntime, rt.hasLegacyCommand(0x69) {
                        let x16 = extractExpeditedRegister("10", from: reply)
                            ?? sendGDB("p10" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        let outcome = rt.dispatchHandler(
                            isLegacy: true,
                            code: 0x69,
                            stopReply: reply,
                            tid: tid ?? "",
                            pc: pc,
                            x0: reqAddr,
                            x1: reqLen,
                            x16: x16
                        )
                        continuesWithSignal = outcome.continuesWithSignal
                        if outcome.detached { break }
                    } else if reqAddr >= 0x1_0000_0000 && reqAddr < 0x80_0000_0000 && (reqAddr & 0x3fff) == 0 &&
                              reqLen >= 0x4000 && reqLen <= 0x8000_0000 && (reqLen & 0x3fff) == 0,
                              let regionInfo = sendGDB(String(format: "qMemoryRegionInfo:%llx", reqAddr)),
                              !regionInfo.contains("error:"),
                              regionInfo.range(of: #"permissions:[^\n;]*x"#, options: .regularExpression) != nil {
                        let resultAddr = blessTXMRegion(addr: reqAddr, length: reqLen)
                        if sessionFlag.isStopped {
                            _ = sendGDB("D")
                            NSLog("[TXMDebugger] 🔌 brk #0x69 祝福过程收到停止信号，已干净 Detach (PID: %d)", pid)
                            break
                        }
                        _ = sendGDB("P0=" + encodeLE64(resultAddr) + threadSuffix)
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        NSLog("[TXMDebugger] ⚡️ 已兼容响应老式 brk #0x69 RX 祝福: addr=0x%llx len=0x%llx -> res=0x%llx", reqAddr, reqLen, resultAddr)
                    } else if reqAddr >= 0x4000 && reqAddr <= 0x4000_0000 && (reqAddr & 0x3fff) == 0 {
                        // OpenJDK 21 BreakGetJITMapping(size_t bytes): x0 传入页对齐字节数 (16KB ~ 1GB)，返回已祝福 RX 镜像起始地址。
                        let resultAddr = blessTXMRegion(addr: 0, length: reqAddr)
                        if sessionFlag.isStopped {
                            _ = sendGDB("D")
                            NSLog("[TXMDebugger] 🔌 brk #0x69 OpenJDK 分配过程收到停止信号，已干净 Detach (PID: %d)", pid)
                            break
                        }
                        _ = sendGDB("P0=" + encodeLE64(resultAddr) + threadSuffix)
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        NSLog("[TXMDebugger] ⚡️ 已响应 OpenJDK brk #0x69 TXM RX 分配: size=0x%llx -> addr=0x%llx", reqAddr, resultAddr)
                    } else {
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        NSLog("[TXMDebugger] ⚡️ 已响应 brk #0x69 探测断点 (pc=0x%llx -> +4)", pc)
                    }
                } else if isBrkInsn {
                    let brkImm = UInt64((insn >> 5) & 0xFFFF)
                    if let rt = lazyScriptRuntime, rt.hasLegacyCommand(brkImm) {
                        let reqAddr = extractExpeditedRegister("00", from: reply)
                            ?? sendGDB("p0" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        let reqLen = extractExpeditedRegister("01", from: reply)
                            ?? sendGDB("p1" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        let x16 = extractExpeditedRegister("10", from: reply)
                            ?? sendGDB("p10" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        let outcome = rt.dispatchHandler(
                            isLegacy: true,
                            code: brkImm,
                            stopReply: reply,
                            tid: tid ?? "",
                            pc: pc,
                            x0: reqAddr,
                            x1: reqLen,
                            x16: x16
                        )
                        continuesWithSignal = outcome.continuesWithSignal
                        if outcome.detached { break }
                    } else if brkImm == 0x1 || (brkImm & 0xfff0) == 0xc470 {
                        // __builtin_trap / Swift fatalError (brk #0x1) 或 ARM64e PAC 校验失败：
                        // 属于不可恢复致命陷阱，绝不能原地 pc+4 跳过造成死循环刷屏，应干净脱离交由系统结束进程。
                        NSLog("[TXMDebugger] ❌ 子进程命中致命陷阱 brk #0x%llx (PID: %d, pc=0x%llx)，干净脱离调试会话", brkImm, pid, pc)
                        _ = sendGDB("D")
                        break
                    } else {
                        if pc == lastUnknownBrkPC {
                            repeatedUnknownBrkCount += 1
                        } else {
                            lastUnknownBrkPC = pc
                            repeatedUnknownBrkCount = 1
                        }
                        if repeatedUnknownBrkCount >= 3 {
                            NSLog("[TXMDebugger] ❌ 子进程在 pc=0x%llx 处重复命中未知 brk #0x%llx (%d 次)，停止跳过并干净脱离 (PID: %d)", pc, brkImm, repeatedUnknownBrkCount, pid)
                            _ = sendGDB("D")
                            break
                        }
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        NSLog("[TXMDebugger] ⚠️ 跳过未知 brk #0x%llx 指令 0x%08x (pc=0x%llx -> +4)", brkImm, insn, pc)
                    }
                } else {
                    if continuesWithSignal {
                        nextResumeCmd = tid.map { "vCont;C05:\($0);c" } ?? "C05"
                    } else {
                        nextResumeCmd = "c"
                    }
                }
            }
        }
    }
}

// MARK: - 对齐 SideStore：Bonjour 动态 RemotePairing 端口自动发现器 (强制绑定主线程 RunLoop.main)

public final class RemotePairingPortDiscoverer: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    public static let shared = RemotePairingPortDiscoverer()
    private var browser: NetServiceBrowser?
    private var remotedBrowser: NetServiceBrowser?
    private var activeServices: [NetService] = []
    private let lock = NSLock()
    private var _discoveredPorts: [UInt16] = []
    private var isStarted = false
    
    private static let persistedPortsKey = "DiscoveredRemotePairingPorts"
    private static let legacyPortKey = "DiscoveredRemotePairingPort"

    /// 优先将非默认 49152 的真实动态端口（如 59981）排在前面，防止 49152 覆盖有效动态端口
    private static func sortPortsPreferringDynamic(_ ports: [UInt16]) -> [UInt16] {
        var unique: [UInt16] = []
        for p in ports where p > 0 && !unique.contains(p) {
            unique.append(p)
        }
        let dynamic = unique.filter { $0 != SideRemoteInstallerService.rsdPort }
        let defaults = unique.filter { $0 == SideRemoteInstallerService.rsdPort }
        return dynamic + defaults
    }

    public var discoveredPort: UInt16? {
        return candidatePorts.first
    }
    
    /// 探测与判定共用的 RSD 候选端口：实时 Bonjour 发现端口 + 持久化数组 + 旧单键兜底。
    /// 保证非 49152 动态端口永远排在默认 49152 之前。
    public var candidatePorts: [UInt16] {
        var raw: [UInt16] = []
        lock.lock()
        let live = _discoveredPorts
        lock.unlock()
        raw.append(contentsOf: live)
        if let savedArray = UserDefaults.standard.array(forKey: Self.persistedPortsKey) as? [Int] {
            for val in savedArray where val > 0 && val <= Int(UInt16.max) {
                raw.append(UInt16(val))
            }
        }
        if let cached = UserDefaults.standard.value(forKey: Self.legacyPortKey) as? Int,
           cached > 0, cached <= Int(UInt16.max) {
            raw.append(UInt16(cached))
        }
        return Self.sortPortsPreferringDynamic(raw)
    }

    public var allDiscoveredPorts: [UInt16] {
        lock.lock()
        defer { lock.unlock() }
        return _discoveredPorts
    }
    
    public func recordDiscoveredPort(_ port: UInt16) {
        guard port > 0 else { return }
        lock.lock()
        _discoveredPorts.removeAll { $0 == port }
        _discoveredPorts.insert(port, at: 0)
        _discoveredPorts = Self.sortPortsPreferringDynamic(_discoveredPorts)
        lock.unlock()

        // 持久化最近最多 6 个端口，动态端口始终置顶，绝不用 49152 覆盖真实动态端口
        var saved: [UInt16] = [port]
        if let existing = UserDefaults.standard.array(forKey: Self.persistedPortsKey) as? [Int] {
            for val in existing where val > 0 && val <= Int(UInt16.max) {
                let u = UInt16(val)
                if !saved.contains(u) { saved.append(u) }
            }
        }
        let sorted = Array(Self.sortPortsPreferringDynamic(saved).prefix(6))
        UserDefaults.standard.set(sorted.map { Int($0) }, forKey: Self.persistedPortsKey)

        let existingLegacy = UserDefaults.standard.integer(forKey: Self.legacyPortKey)
        if port != SideRemoteInstallerService.rsdPort || existingLegacy <= 0 {
            UserDefaults.standard.set(Int(port), forKey: Self.legacyPortKey)
        }
        
        // 发现有效端口后延时安全停止 Bonjour 探测，彻底避免后台 RunLoop 句柄累积导致发热与卡死
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.stopBrowsers()
        }
    }
    
    public func stopBrowsers() {
        self.browser?.stop()
        self.browser?.delegate = nil
        self.browser = nil
        self.remotedBrowser?.stop()
        self.remotedBrowser?.delegate = nil
        self.remotedBrowser = nil
        
        lock.lock()
        for s in activeServices {
            s.stop()
            s.delegate = nil
            s.remove(from: .main, forMode: .common)
        }
        activeServices.removeAll()
        isStarted = false
        lock.unlock()
    }
    
    public func start() {
        let block = { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let alreadyStarted = self.isStarted
            self.isStarted = true
            self.lock.unlock()
            guard !alreadyStarted else { return }
            self.startBrowsersOnMainRunLoop()
        }
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
    
    public func invalidateAndRefresh() {
        lock.lock()
        _discoveredPorts.removeAll()
        isStarted = false
        lock.unlock()

        let refreshBlock = { [weak self] in
            guard let self else { return }
            self.stopBrowsers()
            self.start()
        }
        if Thread.isMainThread {
            refreshBlock()
        } else {
            DispatchQueue.main.async(execute: refreshBlock)
        }
    }

    private func startBrowsersOnMainRunLoop() {
        // 先断开旧浏览器 delegate 再 stop，避免已停止实例的延迟回调重复记录端口/二次 stop。
        self.browser?.delegate = nil
        self.browser?.stop()
        self.remotedBrowser?.delegate = nil
        self.remotedBrowser?.stop()
        
        let b1 = NetServiceBrowser()
        b1.includesPeerToPeer = true
        b1.delegate = self
        b1.schedule(in: .main, forMode: .common)
        b1.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        self.browser = b1
        
        let b2 = NetServiceBrowser()
        b2.includesPeerToPeer = true
        b2.delegate = self
        b2.schedule(in: .main, forMode: .common)
        b2.searchForServices(ofType: "_remoted._tcp.", inDomain: "local.")
        self.remotedBrowser = b2
        
        NSLog("[RemotePairingDiscoverer] 🚀 已在主线程 RunLoop 启动 Bonjour 动态服务探测 (_remotepairing._tcp / _remoted._tcp)")
    }
    
    /// 当后台连接线程发现尚未拿到实时 Bonjour 端口时，主动触发主线程刷新并等待最多 timeout 秒
    public func waitForDiscoveryIfNeeded(timeout: TimeInterval = 1.0) {
        if !allDiscoveredPorts.isEmpty { return }
        DispatchQueue.main.async { [weak self] in
            // 统一走 start() 幂等检查，已有浏览器运行时不再重复创建一套。
            self?.start()
        }
        guard !Thread.isMainThread else { return }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !allDiscoveredPorts.isEmpty {
                break
            }
            Thread.sleep(forTimeInterval: 0.08)
        }
    }
    
    public func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        NSLog("[RemotePairingDiscoverer] 🔍 发现 RemotePairing 服务: %@ (%@), 正在解析端口...", service.name, service.type)
        service.includesPeerToPeer = true
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 4.0)
        lock.lock()
        activeServices.append(service)
        lock.unlock()
    }
    
    public func netServiceDidResolveAddress(_ sender: NetService) {
        if sender.port > 0 {
            let port = UInt16(sender.port)
            recordDiscoveredPort(port)
            NSLog("[RemotePairingDiscoverer] 🎉 成功通过 Bonjour 解析到动态 RemotePairing 端口: %d (服务: %@)", port, sender.name)
        }
        cleanupService(sender)
    }
    
    public func netService(_ sender: NetService, didNotResolve errorDict: [String : NSNumber]) {
        NSLog("[RemotePairingDiscoverer] ⚠️ RemotePairing 端口解析未成功: %@", errorDict)
        cleanupService(sender)
    }
    
    private func cleanupService(_ sender: NetService) {
        sender.stop()
        sender.delegate = nil
        sender.remove(from: .main, forMode: .common)
        lock.lock()
        activeServices.removeAll { $0 === sender }
        lock.unlock()
    }
}

/// 回答 lockdownd 的 `Marco` 并回 `Polo`。
///
/// loopback VPN 过来的连接会被 lockdownd 当作网络 host；没有 heartbeat 时，
/// CoreDeviceProxy 完成 TLS 后会在 tunnel 请求上被挂断（SideInstaller / StikDebug /
/// Feather / minimuxer 都保持同样的 heartbeat）。iOS 每个 pairing 只保留一个 heartbeat，
/// 因此新连接建立前必须先停掉旧的。
final class LockdownHeartbeat {
    private let client: OpaquePointer
    let deviceIP: String
    private let condition = NSCondition()
    private var stopped = false
    private var answered = false
    private var alive = true
    private var thread: Thread?
    var onUnexpectedExit: (() -> Void)?

    /// 当前心跳线程是否仍在正常运行
    var isAlive: Bool {
        condition.lock(); defer { condition.unlock() }
        return alive
    }

    /// idevice 的 `IdeviceError::Heartbeat` 错误码；subCode 1 表示设备即将休眠，2 表示 Marco 迟到。
    private static let heartbeatErrorCode: Int32 = 100

    init(client: OpaquePointer, deviceIP: String) {
        self.client = client
        self.deviceIP = deviceIP
        // 强引用 self：线程必须在退出前执行 run() 的 defer，把 heartbeat client 释放掉。
        let t = Thread { [self] in run() }
        t.name = "gnoix.lockdown.heartbeat"
        t.qualityOfService = .userInitiated
        self.thread = t
        t.start()
    }

    func waitUntilAnswered(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while !answered && !stopped && alive {
            if !condition.wait(until: deadline) {
                break
            }
        }
        return answered
    }

    func stop() {
        condition.lock()
        stopped = true
        condition.broadcast()
        condition.unlock()
    }

    private var isStopped: Bool {
        condition.lock(); defer { condition.unlock() }
        return stopped
    }

    private func run() {
        var unexpectedExit = false
        defer {
            SideFFI.heartbeatClientFree?(client)
            condition.lock()
            alive = false
            condition.broadcast()
            let callback = unexpectedExit ? onUnexpectedExit : nil
            condition.unlock()
            if let callback {
                DispatchQueue.global(qos: .utility).async(execute: callback)
            }
        }
        var wait: UInt64 = 15
        while !isStopped {
            var interval: UInt64 = 0
            if let err = SideFFI.heartbeatGetMarco?(client, wait, &interval) {
                let code = err.pointee.code
                let subCode = err.pointee.sub_code
                SideFFI.ideviceErrorFree?(err)
                if isStopped { return }
                if code == Self.heartbeatErrorCode {
                    // 设备休眠或 Marco 迟到：继续等待，不结束 heartbeat。
                    continue
                }
                NSLog("[SideRemoteInstaller] lockdownd heartbeat 结束 (%@, code=%d, sub=%d)", deviceIP, code, subCode)
                unexpectedExit = true
                return
            }
            if isStopped { return }
            if let err = SideFFI.heartbeatSendPolo?(client) {
                let code = err.pointee.code
                SideFFI.ideviceErrorFree?(err)
                NSLog("[SideRemoteInstaller] lockdownd heartbeat Polo 发送失败 (code=%d)", code)
                unexpectedExit = true
                return
            }
            wait = interval + 5
            condition.lock()
            let firstAnswer = !answered
            answered = true
            if firstAnswer {
                condition.broadcast()
            }
            condition.unlock()
            if firstAnswer {
                NSLog("[SideRemoteInstaller] lockdownd heartbeat 已应答 (%@，间隔 %llu 秒)", deviceIP, interval)
            }
        }
    }
}

/// RemotePairing RSD 调试通道保活器（对齐 StikDebug DebugHeartbeatKeepAlive）：
/// 在常驻 TXM 调试期间以 2~3 秒高频节奏响应 Marco/Polo，避免空闲后系统挂断 CDTunnel。
final class RSDDebugHeartbeatKeepAlive {
    private static let defaultInterval: UInt64 = 2
    private static let maxInterval: UInt64 = 3
    private static let heartbeatErrorCode: Int32 = 100

    private let client: OpaquePointer
    private let lock = NSLock()
    private let stoppedSemaphore = DispatchSemaphore(value: 0)
    private var stopRequested = false
    private var thread: Thread?

    init(client: OpaquePointer) {
        self.client = client
        let t = Thread { [self] in run() }
        t.name = "gnoix.txm.rsd.heartbeat"
        t.qualityOfService = .utility
        self.thread = t
        t.start()
    }

    func stop() {
        lock.lock()
        let alreadyStopped = stopRequested
        stopRequested = true
        lock.unlock()
        if !alreadyStopped {
            _ = stoppedSemaphore.wait(timeout: .now() + .seconds(Int(Self.maxInterval + 1)))
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested
    }

    private static func isFatalHeartbeatError(code: Int32, msg: String) -> Bool {
        let lower = msg.lowercased()
        let fatalPatterns = [
            "eof",
            "broken pipe",
            "brokenpipe",
            "channel closed",
            "connection reset",
            "connectionreset",
            "connection aborted",
            "connectionaborted",
            "not connected",
            "notconnected",
            "unexpectedeof",
            "pipe"
        ]
        if fatalPatterns.contains(where: { lower.contains($0) }) {
            return true
        }
        // idevice FFI Socket(...) 错误（code == 1）只要不是超时或可重试中断，均视为底层隧道已断开
        if (code == 1 || lower.contains("socket("))
            && !lower.contains("timedout")
            && !lower.contains("timeout")
            && !lower.contains("wouldblock")
            && !lower.contains("interrupted") {
            return true
        }
        return false
    }

    private func run() {
        defer {
            SideFFI.heartbeatClientFree?(client)
            stoppedSemaphore.signal()
        }

        var interval = Self.defaultInterval
        var consecutiveErrors = 0
        while !isStopped {
            var suggestedInterval: UInt64 = 0
            if let err = SideFFI.heartbeatGetMarco?(client, interval, &suggestedInterval) {
                let rawAddr = UInt(bitPattern: err)
                var code: Int32 = 0
                var subCode: Int32 = 0
                var msg = ""
                if rawAddr >= 0x100000000 {
                    code = err.pointee.code
                    subCode = err.pointee.sub_code
                    msg = err.pointee.message.flatMap { String(validatingUTF8: $0) } ?? ""
                    SideFFI.ideviceErrorFree?(err)
                }

                if isStopped { break }
                if msg.contains("HeartbeatSleepyTime") || (code == Self.heartbeatErrorCode && subCode == 1) {
                    NSLog("[TXMDebugger] 💓 RSD 心跳收到 SleepyTime，优雅结束")
                    break
                }
                if msg.contains("HeartbeatTimeout") || (code == Self.heartbeatErrorCode && subCode == 2) {
                    consecutiveErrors = 0
                    interval = Self.defaultInterval
                    continue
                }
                if Self.isFatalHeartbeatError(code: code, msg: msg) {
                    NSLog("[TXMDebugger] 💓 RSD 心跳连接已关闭 (%@)", msg)
                    break
                }
                consecutiveErrors += 1
                NSLog("[TXMDebugger] ⚠️ RSD 心跳告警 (code=%d, sub=%d): %@", code, subCode, msg)
                if consecutiveErrors >= 3 {
                    NSLog("[TXMDebugger] 💓 RSD 心跳连续异常 %d 次，主动退出保活循环", consecutiveErrors)
                    break
                }
                interval = Self.defaultInterval
                Thread.sleep(forTimeInterval: 0.25)
                continue
            }

            if isStopped { break }
            consecutiveErrors = 0
            interval = min(max(suggestedInterval, 1), Self.maxInterval)

            if let err = SideFFI.heartbeatSendPolo?(client) {
                var code: Int32 = 0
                var msg = ""
                if UInt(bitPattern: err) >= 0x100000000 {
                    code = err.pointee.code
                    msg = err.pointee.message.flatMap { String(validatingUTF8: $0) } ?? ""
                    SideFFI.ideviceErrorFree?(err)
                }
                if isStopped { break }
                if Self.isFatalHeartbeatError(code: code, msg: msg) {
                    NSLog("[TXMDebugger] 💓 RSD 心跳 Polo 发送时连接已关闭 (%@)", msg)
                    break
                }
                consecutiveErrors += 1
                NSLog("[TXMDebugger] ⚠️ RSD 心跳 Polo 发送失败 (code=%d): %@", code, msg)
                if consecutiveErrors >= 3 {
                    NSLog("[TXMDebugger] 💓 RSD 心跳 Polo 连续失败 %d 次，主动退出保活循环", consecutiveErrors)
                    break
                }
                interval = Self.defaultInterval
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
    }
}

/// 懒加载 JS 协同调试运行时（对齐 StikDebug universal.js / RunJSView）：
/// 仅在客态主动触发 `brk #0x68` 或 `brk #0xf00d (x16 == 2)` 注入自定义 JIT 脚本时才初始化 JSContext。
final class TXMLazyScriptRuntime {
    struct Outcome {
        let continuesWithSignal: Bool
        let detached: Bool
    }

    private let pid: pid_t
    private let sendGDB: (String) -> String?
    private let blessRegion: (UInt64, UInt64) -> UInt64
    private let context: JSContext
    private var didSendDetachOK = false

    init(
        pid: pid_t,
        hasTXM: Bool,
        sendGDB: @escaping (String) -> String?,
        blessRegion: @escaping (UInt64, UInt64) -> UInt64
    ) {
        self.pid = pid
        self.sendGDB = sendGDB
        self.blessRegion = blessRegion

        let ctx = JSContext()!
        self.context = ctx

        let getPidFn: @convention(block) () -> Int = { [pid] in
            Int(pid)
        }
        let sendCommandFn: @convention(block) (String?) -> String = { [weak self] cmd in
            guard let self, let cmd else { return "" }
            let resp = self.sendGDB(cmd) ?? ""
            if cmd == "D", resp == "OK" {
                self.didSendDetachOK = true
            }
            return resp
        }
        let prepareHexFn: @convention(block) (String?, String?) -> String = { [weak self] addrHex, lenHex in
            guard let self,
                  let addrHex, let lenHex,
                  let addr = UInt64(addrHex, radix: 16),
                  let len = UInt64(lenHex, radix: 16) else {
                return ""
            }
            let res = self.blessRegion(addr, len)
            return res != 0 ? "OK" : ""
        }
        let logFn: @convention(block) (String?) -> Void = { msg in
            if let msg {
                NSLog("[TXMDebugger-JS] %@", msg)
            }
        }
        let hasTXMFn: @convention(block) () -> Bool = {
            hasTXM
        }

        ctx.setObject(getPidFn, forKeyedSubscript: "get_pid" as NSString)
        ctx.setObject(sendCommandFn, forKeyedSubscript: "send_command" as NSString)
        ctx.setObject(prepareHexFn, forKeyedSubscript: "__gnoix_prepare_memory_region_hex" as NSString)
        ctx.setObject(logFn, forKeyedSubscript: "log" as NSString)
        ctx.setObject(hasTXMFn, forKeyedSubscript: "hasTXM" as NSString)

        let prelude = """
        var commands = {};
        var legacyCommands = {};
        var continuesWithSignal = true;
        var detached = false;
        var tid = "";
        var pc = 0n;
        var x0 = 0n;
        var x1 = 0n;
        var x16 = 0n;
        function prepare_memory_region(addr, len) {
            const a = (typeof addr === 'bigint') ? addr.toString(16) : BigInt(addr).toString(16);
            const l = (typeof len === 'bigint') ? len.toString(16) : BigInt(len).toString(16);
            return __gnoix_prepare_memory_region_hex(a, l);
        }
        function littleEndianHexStringToNumber(hexStr) {
            const bytes = [];
            for (let i = 0; i < hexStr.length; i += 2) {
                bytes.push(parseInt(hexStr.substr(i, 2), 16));
            }
            let num = 0n;
            for (let i = Math.min(bytes.length, 8) - 1; i >= 0; i--) {
                num = (num << 8n) | BigInt(bytes[i]);
            }
            return num;
        }
        function numberToLittleEndianHexString(num) {
            let v = BigInt(num);
            const bytes = [];
            for (let i = 0; i < 8; i++) {
                bytes.push(Number(v & 0xFFn));
                v >>= 8n;
            }
            return bytes.map(b => b.toString(16).padStart(2, '0')).join('');
        }
        function littleEndianHexToU32(hexStr) {
            const m = hexStr.match(/../g);
            return m ? parseInt(m.reverse().join(''), 16) : 0;
        }
        function extractBrkImmediate(u32) {
            return (u32 >> 5) & 0xFFFF;
        }
        function hexToAscii(hexStr) {
            let str = '';
            for (let i = 0; i < hexStr.length; i += 2) {
                const byte = parseInt(hexStr.substr(i, 2), 16);
                if (byte === 0) break;
                str += String.fromCharCode(byte);
            }
            return str;
        }
        function __gnoix_sync_regs(t, p, r0, r1, r16) {
            tid = t;
            pc = BigInt("0x" + p);
            x0 = BigInt("0x" + r0);
            x1 = BigInt("0x" + r1);
            x16 = BigInt("0x" + r16);
        }
        function __gnoix_eval_script(code) {
            try {
                const value = eval(code);
                return { ok: true, value };
            } catch (err) {
                return { ok: false, message: err ? String(err) : "unknown" };
            }
        }
        function __gnoix_invoke_handler(isLegacy, codeHex, brkResp) {
            const key = Number(BigInt("0x" + codeHex));
            const table = isLegacy ? legacyCommands : commands;
            const fn = table[key];
            if (typeof fn !== 'function') return false;
            fn(brkResp);
            return true;
        }
        """
        ctx.evaluateScript(prelude)
    }

    func hasCommand(_ code: UInt64) -> Bool {
        let script = String(format: "typeof commands[Number(BigInt('0x%llx'))] === 'function'", code)
        return context.evaluateScript(script)?.toBool() ?? false
    }

    func hasLegacyCommand(_ imm: UInt64) -> Bool {
        let script = String(format: "typeof legacyCommands[Number(BigInt('0x%llx'))] === 'function'", imm)
        return context.evaluateScript(script)?.toBool() ?? false
    }

    private func syncRegisters(tid: String, pc: UInt64, x0: UInt64, x1: UInt64, x16: UInt64) {
        let fn = context.objectForKeyedSubscript("__gnoix_sync_regs")
        _ = fn?.call(withArguments: [
            tid,
            String(format: "%llx", pc),
            String(format: "%llx", x0),
            String(format: "%llx", x1),
            String(format: "%llx", x16)
        ])
    }

    private func currentOutcome() -> Outcome {
        let cont = context.objectForKeyedSubscript("continuesWithSignal")?.toBool() ?? true
        let detached = didSendDetachOK || (context.objectForKeyedSubscript("detached")?.toBool() ?? false)
        return Outcome(continuesWithSignal: cont, detached: detached)
    }

    func executeScriptAt(
        address: UInt64,
        length: UInt64,
        tid: String,
        pc: UInt64,
        x0: UInt64,
        x1: UInt64,
        x16: UInt64
    ) -> Outcome {
        guard address != 0, length > 0 else {
            return currentOutcome()
        }
        let maxLen: UInt64 = 256 * 1024
        let targetLen = min(length, maxLen)
        let chunkSize: UInt64 = 0x400
        var offset: UInt64 = 0
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(min(targetLen, 8192)))

        outer: while offset < targetLen {
            let curLen = min(chunkSize, targetLen - offset)
            let cmd = String(format: "m%llx,%llx", address &+ offset, curLen)
            guard let hexResp = sendGDB(cmd), !hexResp.isEmpty, !hexResp.hasPrefix("E") else {
                break
            }
            let clean = hexResp.trimmingCharacters(in: .whitespacesAndNewlines)
            var idx = clean.startIndex
            while idx < clean.endIndex {
                let next = clean.index(idx, offsetBy: 2, limitedBy: clean.endIndex) ?? clean.endIndex
                if clean.distance(from: idx, to: next) < 2 { break }
                if let b = UInt8(clean[idx..<next], radix: 16) {
                    if b == 0 { break outer }
                    bytes.append(b)
                }
                idx = next
            }
            offset &+= curLen
        }

        guard let scriptText = String(bytes: bytes, encoding: .utf8), !scriptText.isEmpty else {
            NSLog("[TXMDebugger-JS] ⚠️ 读取动态 JIT 脚本失败或为空 (addr=0x%llx, len=0x%llx)", address, length)
            return currentOutcome()
        }

        syncRegisters(tid: tid, pc: pc, x0: x0, x1: x1, x16: x16)
        didSendDetachOK = false
        let evalFn = context.objectForKeyedSubscript("__gnoix_eval_script")
        let res = evalFn?.call(withArguments: [scriptText])
        let ok = res?.objectForKeyedSubscript("ok")?.toBool() ?? false
        if ok {
            NSLog("[TXMDebugger-JS] ✅ 已执行客态动态 JIT 脚本 (%d bytes, pid=%d)", bytes.count, pid)
        } else {
            let errMsg = res?.objectForKeyedSubscript("message")?.toString() ?? "unknown"
            NSLog("[TXMDebugger-JS] ❌ 动态 JIT 脚本执行异常: %@", errMsg)
        }
        return currentOutcome()
    }

    func dispatchHandler(
        isLegacy: Bool,
        code: UInt64,
        stopReply: String,
        tid: String,
        pc: UInt64,
        x0: UInt64,
        x1: UInt64,
        x16: UInt64
    ) -> Outcome {
        syncRegisters(tid: tid, pc: pc, x0: x0, x1: x1, x16: x16)
        didSendDetachOK = false
        let invokeFn = context.objectForKeyedSubscript("__gnoix_invoke_handler")
        _ = invokeFn?.call(withArguments: [isLegacy, String(format: "%llx", code), stopReply])
        return currentOutcome()
    }
}



