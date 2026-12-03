import Foundation
import Network
import Combine

/// 网络接口状态监听器 (用于诊断蜂窝网络与 Wi-Fi 状态，支持断网与开网实时感知)
public final class CellularNetworkChecker: ObservableObject {
    public static let shared = CellularNetworkChecker()
    
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "cn.oily.Gnoix.network.monitor")
    
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var isWiFi: Bool = false
    @Published public private(set) var isCellularOnly: Bool = false
    
    private var stateChangeHandlers: [(NWPath) -> Void] = []
    private var cancelCallbacks: [() -> Void] = []
    private let handlerLock = NSLock()
    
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
            let cellularOnly = path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
            
            DispatchQueue.main.async {
                self.isConnected = connected
                self.isWiFi = wifi
                self.isCellularOnly = cellularOnly
            }
            
            self.handlerLock.lock()
            let handlers = self.stateChangeHandlers
            self.handlerLock.unlock()
            for handler in handlers {
                handler(path)
            }
        }
        monitor.start(queue: queue)
    }
    
    /// 检查当前网络通道适配状态
    public var connectionAdvice: String? {
        if isNoWiFi && isConnected {
            return "提示：当前处于蜂窝移动网络环境，Gnoix 已自动开启免 Wi-Fi 蜂窝直连通道。"
        }
        return nil
    }
    
    /// 异步等待用户关闭蜂窝网络 (检测到蜂窝断开或无网络时立即返回 true)
    public func waitForCellularToTurnOff(timeoutSeconds: Double = 35.0) async -> Bool {
        // 如果当前已经没有蜂窝或者断网了，直接返回
        if !isCellularOnly || !isConnected {
            return true
        }
        
        return await withCheckedContinuation { continuation in
            var hasResumed = false
            let resumeOnce: (Bool) -> Void = { result in
                if !hasResumed {
                    hasResumed = true
                    continuation.resume(returning: result)
                }
            }
            
            let handler: (NWPath) -> Void = { path in
                let cellular = path.usesInterfaceType(.cellular)
                let satisfied = (path.status == .satisfied)
                // 当蜂窝关闭或者整个网络断开时判定为已关闭
                if !cellular || !satisfied {
                    resumeOnce(true)
                }
            }
            
            self.handlerLock.lock()
            self.stateChangeHandlers.append(handler)
            self.cancelCallbacks.append {
                resumeOnce(false)
            }
            self.handlerLock.unlock()
            
            // 超时保护
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                guard let self = self else { return }
                self.handlerLock.lock()
                self.stateChangeHandlers.removeAll()
                self.cancelCallbacks.removeAll()
                self.handlerLock.unlock()
                resumeOnce(false)
            }
        }
    }
    
    /// 异步等待用户重新开启蜂窝网络恢复连接
    public func waitForNetworkToRestore(timeoutSeconds: Double = 35.0) async -> Bool {
        if isConnected && (isCellularOnly || isWiFi) {
            return true
        }
        
        return await withCheckedContinuation { continuation in
            var hasResumed = false
            let resumeOnce: (Bool) -> Void = { result in
                if !hasResumed {
                    hasResumed = true
                    continuation.resume(returning: result)
                }
            }
            
            let handler: (NWPath) -> Void = { path in
                if path.status == .satisfied {
                    resumeOnce(true)
                }
            }
            
            self.handlerLock.lock()
            self.stateChangeHandlers.append(handler)
            self.cancelCallbacks.append {
                resumeOnce(false)
            }
            self.handlerLock.unlock()
            
            // 超时保护
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                guard let self = self else { return }
                self.handlerLock.lock()
                self.stateChangeHandlers.removeAll()
                self.cancelCallbacks.removeAll()
                self.handlerLock.unlock()
                resumeOnce(false)
            }
        }
    }
}
