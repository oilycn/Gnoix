import Darwin
import Foundation
import Libbox
import Network
import NetworkExtension

/// 512KB 环形脱敏日志写入器（主 App 通过 IPC `logs` 读取）。
final class ExtensionRingLogger {
    private let lock = NSLock()
    private let logURL: URL
    private let formatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    init(workingDirectory: URL) {
        self.logURL = workingDirectory.appendingPathComponent(ProxySharedConstants.logFileName)
    }

    func append(_ message: String) {
        let redacted = ProxyLogRedactor.redact(message).trimmingCharacters(in: .newlines)
        guard !redacted.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }

        let line = "[\(formatter.string(from: Date()))] \(redacted)\n"
        guard let lineData = line.data(using: .utf8) else { return }

        let fm = FileManager.default
        if !fm.fileExists(atPath: logURL.path) {
            try? lineData.write(to: logURL, options: [.atomic])
            ProxySharedConstants.applySensitiveFileProtection(at: logURL)
            return
        }

        if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
           let fileSize = attrs[.size] as? NSNumber,
           fileSize.intValue + lineData.count > ProxySharedConstants.maxLogBytes,
           let existing = try? Data(contentsOf: logURL) {
            let keepCount = min(existing.count, ProxySharedConstants.maxLogBytes / 2)
            let trimmed = existing.suffix(keepCount)
            if let nl = trimmed.firstIndex(of: 0x0A) {
                let aligned = Data(trimmed[trimmed.index(after: nl)...])
                try? (aligned + lineData).write(to: logURL, options: [.atomic])
            } else {
                try? (trimmed + lineData).write(to: logURL, options: [.atomic])
            }
            return
        }

        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: lineData)
        }
    }

    func readRecentLines(limit: Int = 250) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let raw = try? String(contentsOf: logURL, encoding: .utf8) else { return [] }
        let lines = raw.components(separatedBy: "\n").filter { !$0.isEmpty }
        if lines.count <= limit {
            return lines.map { ProxyLogRedactor.redact($0) }
        }
        return lines.suffix(limit).map { ProxyLogRedactor.redact($0) }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: logURL)
    }
}

// MARK: - Libbox PlatformInterface & CommandServerHandler 实现

final class ExtensionPlatformInterface: NSObject, LibboxPlatformInterfaceProtocol, LibboxCommandServerHandlerProtocol {
    private weak var provider: NEPacketTunnelProvider?
    private let logger: ExtensionRingLogger
    private var nwMonitor: NWPathMonitor?
    private var nwListener: (any LibboxInterfaceUpdateListenerProtocol)?
    private let monitorQueue = DispatchQueue(label: "cn.oily.gnoix.proxy.netmonitor")

    init(provider: NEPacketTunnelProvider, logger: ExtensionRingLogger) {
        self.provider = provider
        self.logger = logger
        super.init()
    }

    // MARK: LibboxCommandServerHandlerProtocol

    func getSystemProxyStatus() throws -> LibboxSystemProxyStatus {
        let status = LibboxSystemProxyStatus()
        status.available = false
        status.enabled = false
        return status
    }

    func serviceReload() throws {
        logger.append("[Kernel] 请求重载配置")
    }

    func serviceStop() throws {
        logger.append("[Kernel] 请求停止服务")
    }

    func setSystemProxyEnabled(_ enabled: Bool) throws {}

    func writeDebugMessage(_ message: String?) {
        guard let message, !message.isEmpty else { return }
        logger.append(message)
    }

    // MARK: LibboxPlatformInterfaceProtocol

    func usePlatformAutoDetectControl() -> Bool {
        false
    }

    func autoDetectControl(_ fd: Int32) throws {}

    func underNetworkExtension() -> Bool {
        true
    }

    func includeAllNetworks() -> Bool {
        false
    }

    func useProcFS() -> Bool {
        false
    }

    func localDNSTransport() -> (any LibboxLocalDNSTransportProtocol)? {
        nil
    }

    func clearDNSCache() {}

    func readWIFIState() -> LibboxWIFIState? {
        nil
    }

    func systemCertificates() -> (any LibboxStringIteratorProtocol)? {
        nil
    }

    func send(_ notification: LibboxNotification?) throws {}

    func findConnectionOwner(
        _ ipProtocol: Int32,
        sourceAddress: String?,
        sourcePort: Int32,
        destinationAddress: String?,
        destinationPort: Int32
    ) throws -> LibboxConnectionOwner {
        throw NSError(domain: "GnoixProxyTunnel", code: 1, userInfo: [NSLocalizedDescriptionKey: "iOS 沙盒不支持跨进程归属查询"])
    }

    func openTun(_ options: (any LibboxTunOptionsProtocol)?, ret0_: UnsafeMutablePointer<Int32>?) throws {
        guard let provider else {
            throw NSError(domain: "GnoixProxyTunnel", code: 2, userInfo: [NSLocalizedDescriptionKey: "TunnelProvider 已释放"])
        }
        guard let options else {
            throw NSError(domain: "GnoixProxyTunnel", code: 3, userInfo: [NSLocalizedDescriptionKey: "缺少 LibboxTunOptions"])
        }

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        if options.getAutoRoute() {
            settings.mtu = NSNumber(value: options.getMTU())

            if let dnsBox = try? options.getDNSServerAddress() {
                let dnsSettings = NEDNSSettings(servers: [dnsBox.value])
                dnsSettings.matchDomains = [""]
                settings.dnsSettings = dnsSettings
            }

            // IPv4 地址与路由
            var ipv4Addresses: [String] = []
            var ipv4Masks: [String] = []
            if let it4 = options.getInet4Address() {
                while it4.hasNext() {
                    if let prefix = it4.next() {
                        ipv4Addresses.append(prefix.address())
                        ipv4Masks.append(prefix.mask())
                    }
                }
            }
            if !ipv4Addresses.isEmpty {
                let ipv4 = NEIPv4Settings(addresses: ipv4Addresses, subnetMasks: ipv4Masks)
                var included4: [NEIPv4Route] = []
                if let routeIt4 = options.getInet4RouteAddress() {
                    while routeIt4.hasNext() {
                        if let prefix = routeIt4.next() {
                            included4.append(NEIPv4Route(destinationAddress: prefix.address(), subnetMask: prefix.mask()))
                        }
                    }
                }
                if included4.isEmpty {
                    included4 = [NEIPv4Route.default()]
                }
                if ipv4Addresses.contains("10.7.0.2") {
                    included4.append(NEIPv4Route(destinationAddress: "10.7.0.1", subnetMask: "255.255.255.255"))
                }
                ipv4.includedRoutes = included4

                var excluded4: [NEIPv4Route] = []
                if let exclIt4 = options.getInet4RouteExcludeAddress() {
                    while exclIt4.hasNext() {
                        if let prefix = exclIt4.next() {
                            excluded4.append(NEIPv4Route(destinationAddress: prefix.address(), subnetMask: prefix.mask()))
                        }
                    }
                }
                if !excluded4.isEmpty {
                    ipv4.excludedRoutes = excluded4
                }
                settings.ipv4Settings = ipv4
            }

            // IPv6 地址与路由
            var ipv6Addresses: [String] = []
            var ipv6Prefixes: [NSNumber] = []
            if let it6 = options.getInet6Address() {
                while it6.hasNext() {
                    if let prefix = it6.next() {
                        ipv6Addresses.append(prefix.address())
                        ipv6Prefixes.append(NSNumber(value: prefix.prefix()))
                    }
                }
            }
            if !ipv6Addresses.isEmpty {
                let ipv6 = NEIPv6Settings(addresses: ipv6Addresses, networkPrefixLengths: ipv6Prefixes)
                var included6: [NEIPv6Route] = []
                if let routeIt6 = options.getInet6RouteAddress() {
                    while routeIt6.hasNext() {
                        if let prefix = routeIt6.next() {
                            included6.append(NEIPv6Route(destinationAddress: prefix.address(), networkPrefixLength: NSNumber(value: prefix.prefix())))
                        }
                    }
                }
                if included6.isEmpty {
                    included6 = [NEIPv6Route.default()]
                }
                ipv6.includedRoutes = included6

                var excluded6: [NEIPv6Route] = []
                if let exclIt6 = options.getInet6RouteExcludeAddress() {
                    while exclIt6.hasNext() {
                        if let prefix = exclIt6.next() {
                            excluded6.append(NEIPv6Route(destinationAddress: prefix.address(), networkPrefixLength: NSNumber(value: prefix.prefix())))
                        }
                    }
                }
                if !excluded6.isEmpty {
                    ipv6.excludedRoutes = excluded6
                }
                settings.ipv6Settings = ipv6
            }
        }

        let ipv4Desc = (settings.ipv4Settings?.addresses ?? []).joined(separator: ",")
        let dnsDesc = (settings.dnsSettings?.servers ?? []).joined(separator: ",")
        let inCount = settings.ipv4Settings?.includedRoutes?.count ?? 0
        let exCount = settings.ipv4Settings?.excludedRoutes?.count ?? 0
        logger.append("[TUN] 正在应用网卡配置 (ip=\(ipv4Desc), dns=\(dnsDesc), mtu=\(options.getMTU()), +\(inCount)/-\(exCount) 路由)")

        let semaphore = DispatchSemaphore(value: 0)
        var settingsError: Error?
        let settingsStartedAt = Date()
        provider.setTunnelNetworkSettings(settings) { err in
            settingsError = err
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + 15) == .timedOut {
            throw NSError(domain: "GnoixProxyTunnel", code: 5, userInfo: [NSLocalizedDescriptionKey: "设置系统虚拟网卡超时 (15s)"])
        }

        if let settingsError {
            throw settingsError
        }
        let settingsElapsedMs = Int(Date().timeIntervalSince(settingsStartedAt) * 1000)
        logger.append("[TUN] 系统网卡配置完成，耗时 \(settingsElapsedMs)ms")

        var tunFD: Int32 = -1
        var fdSource = "unknown"
        let scannedFD = LibboxGetTunnelFileDescriptor()
        if scannedFD >= 0 {
            tunFD = scannedFD
            fdSource = "fdscan"
        } else if let flowFD = provider.packetFlow.value(forKeyPath: "socket.fileDescriptor") as? Int32, flowFD >= 0 {
            tunFD = flowFD
            fdSource = "packetFlow"
        }
        guard tunFD >= 0 else {
            throw NSError(domain: "GnoixProxyTunnel", code: 4, userInfo: [NSLocalizedDescriptionKey: "无法获取系统 TUN 文件描述符"])
        }
        ret0_?.pointee = tunFD
        logger.append("[TUN] 已创建虚拟网卡 (mtu=\(options.getMTU()), fd=\(tunFD), src=\(fdSource))")
    }

    func startDefaultInterfaceMonitor(_ listener: (any LibboxInterfaceUpdateListenerProtocol)?) throws {
        nwListener = listener
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.notifyInterfaceUpdate(path: path)
        }
        monitor.start(queue: monitorQueue)
        nwMonitor = monitor
    }

    func closeDefaultInterfaceMonitor(_ listener: (any LibboxInterfaceUpdateListenerProtocol)?) throws {
        nwMonitor?.cancel()
        nwMonitor = nil
        nwListener = nil
    }

    private func notifyInterfaceUpdate(path: Network.NWPath) {
        guard let listener = nwListener else { return }
        if path.status == .unsatisfied {
            listener.updateDefaultInterface("", interfaceIndex: -1, isExpensive: false, isConstrained: false)
            return
        }
        let excludedPrefixes = ["utun", "ipsec", "lo", "awdl", "llw", "bridge", "anpi"]
        let physicalInterfaces = path.availableInterfaces.filter { iface in
            !excludedPrefixes.contains(where: { iface.name.hasPrefix($0) })
        }
        let defaultIface = physicalInterfaces.first(where: {
            $0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet
        }) ?? physicalInterfaces.first
        let name = defaultIface?.name ?? ""
        let idx = name.isEmpty ? Int32(-1) : Int32(if_nametoindex(name))
        listener.updateDefaultInterface(
            name,
            interfaceIndex: idx,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
    }

    func getInterfaces() throws -> any LibboxNetworkInterfaceIteratorProtocol {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return ArrayNetworkInterfaceIterator([])
        }
        defer { freeifaddrs(ifaddrPtr) }

        var grouped: [String: (mtu: Int32, flags: Int32, addrs: [String])] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let addr = cursor {
            defer { cursor = addr.pointee.ifa_next }
            guard let cName = addr.pointee.ifa_name else { continue }
            let name = String(cString: cName)
            let flags = Int32(addr.pointee.ifa_flags)
            guard let sa = addr.pointee.ifa_addr else { continue }
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }

            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len: socklen_t = family == AF_INET ? socklen_t(MemoryLayout<sockaddr_in>.size) : socklen_t(MemoryLayout<sockaddr_in6>.size)
            if getnameinfo(sa, len, &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostBuf).components(separatedBy: "%").first ?? ""
                guard !ip.isEmpty else { continue }
                let prefixLen = Self.prefixLength(from: addr.pointee.ifa_netmask, family: family)
                var entry = grouped[name] ?? (mtu: 1500, flags: flags, addrs: [])
                entry.addrs.append("\(ip)/\(prefixLen)")
                grouped[name] = entry
            }
        }

        let interfaces: [LibboxNetworkInterface] = grouped.compactMap { name, info in
            let iface = LibboxNetworkInterface()
            iface.name = name
            iface.index = Int32(if_nametoindex(name))
            iface.mtu = info.mtu
            iface.flags = info.flags
            iface.addresses = ArrayStringIterator(info.addrs)
            if name.hasPrefix("en") {
                iface.type = LibboxInterfaceTypeWIFI
            } else if name.hasPrefix("pdp_ip") {
                iface.type = LibboxInterfaceTypeCellular
            } else {
                iface.type = LibboxInterfaceTypeOther
            }
            return iface
        }
        return ArrayNetworkInterfaceIterator(interfaces)
    }

    /// 将 `ifa_netmask` 转为 CIDR 前缀位数，确保传入 `libbox` 的接口地址符合 `netip.MustParsePrefix` 格式。
    private static func prefixLength(from netmaskPtr: UnsafeMutablePointer<sockaddr>?, family: Int32) -> Int {
        guard let netmaskPtr else {
            return family == AF_INET ? 32 : 128
        }
        if family == AF_INET {
            let sin = UnsafeRawPointer(netmaskPtr).assumingMemoryBound(to: sockaddr_in.self).pointee
            return withUnsafeBytes(of: sin.sin_addr) { raw in
                raw.reduce(0) { $0 + $1.nonzeroBitCount }
            }
        } else {
            let sin6 = UnsafeRawPointer(netmaskPtr).assumingMemoryBound(to: sockaddr_in6.self).pointee
            return withUnsafeBytes(of: sin6.sin6_addr) { raw in
                raw.reduce(0) { $0 + $1.nonzeroBitCount }
            }
        }
    }
}

private final class ArrayStringIterator: NSObject, LibboxStringIteratorProtocol {
    private let items: [String]
    private var idx: Int = 0

    init(_ items: [String]) {
        self.items = items
        super.init()
    }

    func hasNext() -> Bool {
        idx < items.count
    }

    func len() -> Int32 {
        Int32(items.count)
    }

    func next() -> String {
        guard idx < items.count else { return "" }
        let val = items[idx]
        idx += 1
        return val
    }
}

private final class ArrayNetworkInterfaceIterator: NSObject, LibboxNetworkInterfaceIteratorProtocol {
    private let items: [LibboxNetworkInterface]
    private var idx: Int = 0

    init(_ items: [LibboxNetworkInterface]) {
        self.items = items
        super.init()
    }

    func hasNext() -> Bool {
        idx < items.count
    }

    func next() -> LibboxNetworkInterface? {
        guard idx < items.count else { return nil }
        let val = items[idx]
        idx += 1
        return val
    }
}
