import Foundation
import Network
import Combine

public enum NetworkStatus {
    case connected
    case disconnected
    case uncertain
}

public final class NetworkMonitor: ObservableObject {
    public static let shared = NetworkMonitor()
    
    private let monitor: NWPathMonitor
    private let monitorQueue = DispatchQueue(label: "com.gnoix.networkmonitor")
    private var lastNotifiedConnectionState: Bool?
    
    @Published public private(set) var status: NetworkStatus = .uncertain
    @Published public private(set) var isConnected: Bool = true
    @Published public private(set) var connectionType: NWInterface.InterfaceType? = nil
    
    private init() {
        monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                self?.updateStatus(path)
            }
        }
        monitor.start(queue: monitorQueue)
    }
    
    deinit {
        monitor.cancel()
    }
    
    private func updateStatus(_ path: NWPath) {
        let wasConnected = isConnected
        isConnected = path.status == .satisfied
        connectionType = nil
        
        for interface in path.availableInterfaces {
            if interface.type == .wifi {
                connectionType = .wifi
                break
            } else if interface.type == .cellular {
                connectionType = .cellular
                break
            } else if interface.type == .wiredEthernet {
                connectionType = .wiredEthernet
                break
            }
        }
        
        if isConnected {
            status = .connected
            if path.status == .satisfied && path.usesInterfaceType(.wifi) {
                connectionType = .wifi
            } else if path.status == .satisfied && path.usesInterfaceType(.cellular) {
                connectionType = .cellular
            }
        } else {
            status = .disconnected
        }

        NotificationCenter.default.post(name: .networkStatusChanged, object: nil)

        if lastNotifiedConnectionState == nil || wasConnected != isConnected {
            if isConnected {
                NotificationCenter.default.post(name: .networkReconnected, object: nil)
            } else {
                NotificationCenter.default.post(name: .networkDisconnected, object: nil)
            }
        }
        lastNotifiedConnectionState = isConnected
    }
    
    public var isOnWiFi: Bool {
        connectionType == .wifi
    }
    
    public var isOnCellular: Bool {
        connectionType == .cellular
    }
    
    public var isOnEthernet: Bool {
        connectionType == .wiredEthernet
    }
}

extension Notification.Name {
    public static let networkStatusChanged = Notification.Name("networkStatusChanged")
    public static let networkReconnected = Notification.Name("networkReconnected")
    public static let networkDisconnected = Notification.Name("networkDisconnected")
}
