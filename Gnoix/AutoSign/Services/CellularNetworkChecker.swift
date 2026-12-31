import Foundation
import Network
import Combine

/// 网络接口状态监听器 (用于诊断蜂窝网络与 Wi-Fi 状态，支持断网与开网实时感知)
public final class CellularNetworkChecker: ObservableObject {
    public static let shared = CellularNetworkChecker()
    
    private let monitor = NWPathMonitor()
    /// 专用蜂窝数据路径监听器：绕过 VPN/TUN 导致的默认路径 `.other` 遮蔽，并排除 VoLTE/IMS，准确反映蜂窝数据开关状态。
    private let cellularMonitor = NWPathMonitor(requiredInterfaceType: .cellular)
    private let queue = DispatchQueue(label: "cn.oily.Gnoix.network.monitor")
    
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var isWiFi: Bool = false
    @Published public private(set) var isCellularOnly: Bool = false
    @Published public private(set) var isCellularDataAvailable: Bool = false
    
    private var stateChangeHandlers: [(NWPath) -> Void] = []
    private var cellularChangeHandlers: [(NWPath) -> Void] = []
    private var cancelCallbacks: [() -> Void] = []
    private let handlerLock = NSLock()
    private var hasReceivedCellularPath: Bool = false
    private var latestCellularSatisfied: Bool = false
    private var latestWiFiSatisfied: Bool = false
    
    /// 同步实时读取蜂窝互联网数据是否开启（兼容开启任何回环 VPN / 代理隧道）
    public var isCellularDataActiveNow: Bool {
        handlerLock.lock()
        let received = hasReceivedCellularPath
        let satisfied = latestCellularSatisfied
        handlerLock.unlock()
        if received {
            return satisfied
        }
        if cellularMonitor.currentPath.status == .satisfied {
            return true
        }
        return NetworkInterface.isCellularInterfaceActive()
    }
    
    /// 是否处于免 Wi-Fi (未连接 Wi-Fi) 状态 (0 延迟即时感知，结合底层物理网卡 en0 真实局域网 IPv4 状态)
    public var isNoWiFi: Bool {
        // 1. 优先检查物理 Wi-Fi 网卡 en0 是否已分配真实局域网 IPv4 地址 (如 192.168.x.x / 10.x.x.x / 172.x.x.x)。
        // 当用户同时开启 LocalDevVPN / 小火箭 / Clash 等 TUN 虚拟网卡时，NWPathMonitor.currentPath 会变成 .other
        // (usesInterfaceType(.wifi) == false)，若不先看 en0 真实 IP 会把「Wi-Fi + VPN」误判为纯蜂窝网络！
        if Self.isWiFiInterfaceActive() {
            return false
        }

        // 2. 兼容纯 IPv6 无线局域网：若系统路径明确报告正使用 .wifi 接口，同样视为已连 Wi-Fi
        let current = monitor.currentPath
        if current.usesInterfaceType(.wifi) {
            return false
        }

        return true
    }
    
    /// 检查 iOS 物理 Wi-Fi 网卡 en0 是否处于活跃且已分配有效局域网 IPv4 地址
    /// 注意：不能把 AF_INET6 的 fe80:: 链路本地地址算作已连入局域网（iOS 仅打开 Wi-Fi 开关未连路由器时 en0 也会有 fe80::）
    public static func isWiFiInterfaceActive() -> Bool {
        NetworkInterface.isWiFiActive()
    }
    
    /// 主动取消当前所有网络等待流程
    public func cancelWait() {
        handlerLock.lock()
        stateChangeHandlers.removeAll()
        cellularChangeHandlers.removeAll()
        let callbacks = cancelCallbacks
        cancelCallbacks.removeAll()
        handlerLock.unlock()
        for cb in callbacks {
            cb()
        }
    }
    
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let connected = (path.status == .satisfied)
            let wifi = path.usesInterfaceType(.wifi)
            let wifiActive = wifi || Self.isWiFiInterfaceActive()
            
            self.handlerLock.lock()
            self.latestWiFiSatisfied = wifi
            let cellularSatisfied = self.hasReceivedCellularPath
                ? self.latestCellularSatisfied
                : (path.usesInterfaceType(.cellular) || NetworkInterface.isCellularInterfaceActive())
            let handlers = self.stateChangeHandlers
            self.handlerLock.unlock()
            
            let cellularOnly = cellularSatisfied && !wifiActive
            DispatchQueue.main.async {
                self.isConnected = connected
                self.isWiFi = wifi
                self.isCellularOnly = cellularOnly
                self.isCellularDataAvailable = cellularSatisfied
            }
            
            for handler in handlers {
                handler(path)
            }
        }
        
        cellularMonitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let cellularSatisfied = (path.status == .satisfied)
            
            self.handlerLock.lock()
            self.hasReceivedCellularPath = true
            self.latestCellularSatisfied = cellularSatisfied
            let wifiActive = self.latestWiFiSatisfied || Self.isWiFiInterfaceActive()
            let handlers = self.cellularChangeHandlers
            self.handlerLock.unlock()
            
            let cellularOnly = cellularSatisfied && !wifiActive
            DispatchQueue.main.async {
                self.isCellularDataAvailable = cellularSatisfied
                self.isCellularOnly = cellularOnly
            }
            
            for handler in handlers {
                handler(path)
            }
        }
        
        monitor.start(queue: queue)
        cellularMonitor.start(queue: queue)
    }
    
    /// 检查当前网络通道适配状态
    public var connectionAdvice: String? {
        if isNoWiFi && isConnected {
            return "提示：当前处于蜂窝移动网络环境，Gnoix 已自动开启免 Wi-Fi 蜂窝直连通道。"
        }
        return nil
    }
    
    /// 异步等待用户关闭蜂窝网络 (兼容开启任何 VPN 回环，以专用蜂窝监听器 + 轻量轮询为准)
    public func waitForCellularToTurnOff(timeoutSeconds: Double = 35.0) async -> Bool {
        // 只有真实蜂窝数据已经关闭时才立即返回 true
        if !isCellularDataActiveNow {
            return true
        }
        
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var hasResumed = false
            var pollTimer: DispatchSourceTimer?
            
            let resumeOnce: (Bool) -> Void = { [weak self] result in
                lock.lock()
                guard !hasResumed else {
                    lock.unlock()
                    return
                }
                hasResumed = true
                let timerToCancel = pollTimer
                pollTimer = nil
                lock.unlock()
                
                timerToCancel?.cancel()
                if let self {
                    self.handlerLock.lock()
                    self.cellularChangeHandlers.removeAll()
                    self.cancelCallbacks.removeAll()
                    self.handlerLock.unlock()
                }
                continuation.resume(returning: result)
            }
            
            let handler: (NWPath) -> Void = { path in
                if path.status != .satisfied {
                    resumeOnce(true)
                }
            }
            
            self.handlerLock.lock()
            self.cellularChangeHandlers.append(handler)
            self.cancelCallbacks.append {
                resumeOnce(false)
            }
            self.handlerLock.unlock()
            
            // 二次复核，防止在注册 handler 的瞬态窗口内蜂窝已断开
            if !self.isCellularDataActiveNow {
                resumeOnce(true)
                return
            }
            
            // 200ms 轻量兜底轮询，防止极端情况下 NWPathMonitor 回调延迟或丢失
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
            timer.setEventHandler { [weak self] in
                guard let self else {
                    resumeOnce(false)
                    return
                }
                if !self.isCellularDataActiveNow {
                    resumeOnce(true)
                }
            }
            lock.lock()
            if hasResumed {
                lock.unlock()
                timer.cancel()
                return
            }
            pollTimer = timer
            lock.unlock()
            timer.resume()
            
            // 超时保护
            self.queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                resumeOnce(false)
            }
        }
    }
    
    /// 异步等待用户重新开启蜂窝网络或连接 Wi-Fi 恢复网络连接 (兼容开启任何 VPN 回环)
    public func waitForNetworkToRestore(timeoutSeconds: Double = 35.0) async -> Bool {
        if isCellularDataActiveNow || Self.isWiFiInterfaceActive() || monitor.currentPath.usesInterfaceType(.wifi) {
            return true
        }
        
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var hasResumed = false
            var pollTimer: DispatchSourceTimer?
            
            let resumeOnce: (Bool) -> Void = { [weak self] result in
                lock.lock()
                guard !hasResumed else {
                    lock.unlock()
                    return
                }
                hasResumed = true
                let timerToCancel = pollTimer
                pollTimer = nil
                lock.unlock()
                
                timerToCancel?.cancel()
                if let self {
                    self.handlerLock.lock()
                    self.stateChangeHandlers.removeAll()
                    self.cellularChangeHandlers.removeAll()
                    self.cancelCallbacks.removeAll()
                    self.handlerLock.unlock()
                }
                continuation.resume(returning: result)
            }
            
            let wifiHandler: (NWPath) -> Void = { path in
                if path.usesInterfaceType(.wifi) {
                    resumeOnce(true)
                }
            }
            let cellularHandler: (NWPath) -> Void = { path in
                if path.status == .satisfied {
                    resumeOnce(true)
                }
            }
            
            self.handlerLock.lock()
            self.stateChangeHandlers.append(wifiHandler)
            self.cellularChangeHandlers.append(cellularHandler)
            self.cancelCallbacks.append {
                resumeOnce(false)
            }
            self.handlerLock.unlock()
            
            // 二次复核
            if self.isCellularDataActiveNow || Self.isWiFiInterfaceActive() || self.monitor.currentPath.usesInterfaceType(.wifi) {
                resumeOnce(true)
                return
            }
            
            // 250ms 轻量兜底轮询
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
            timer.setEventHandler { [weak self] in
                guard let self else {
                    resumeOnce(false)
                    return
                }
                if self.isCellularDataActiveNow || Self.isWiFiInterfaceActive() || self.monitor.currentPath.usesInterfaceType(.wifi) {
                    resumeOnce(true)
                }
            }
            lock.lock()
            if hasResumed {
                lock.unlock()
                timer.cancel()
                return
            }
            pollTimer = timer
            lock.unlock()
            timer.resume()
            
            // 超时保护
            self.queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                resumeOnce(false)
            }
        }
    }
}
