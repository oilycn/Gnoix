import Darwin
import Foundation

/// 单节点测速结果。UDP 协议（Hysteria2/TUIC）没有 TCP 端口可测，
/// 明确区分「不可测」与「超时」，避免误报为节点故障。
public enum ProxyLatencyResult: Sendable {
    case success(Int)
    case timeout
    case unsupportedUDP
}

/// 纯 Swift 并发节点 TCP 建连延迟测速器（仅测端到端建连 RTT，不上传或发送凭据）。
public enum ProxyLatencyTester {
    /// 单次建连的内部结果：pathUnavailable 表示无可用物理网卡路径，与节点本身超时区分。
    private enum ConnectOutcome {
        case success(Int)
        case timeout
        case pathUnavailable
    }

    /// 单节点纯 TCP 握手测速（QX 第一延迟口径）：
    /// 1. 先解析真实 IP（不计入握手时间）；若检出 FakeIP (198.18.0.0/15 或 fc00::/18)，改走 DoH 获取真实 IP；
    /// 2. VPN 已开启时通过 `IP_BOUND_IF` / `IPV6_BOUND_IF` 将测速 Socket 直接绑定物理网卡（en0 / pdp_ip*），
    ///    彻底绕过自身 TUN 虚高假延迟（绝不回退走 TUN，避免 sing-box stack=system 秒回 SYN-ACK 造出 1-5ms 假数）。
    public static func measureTCPConnect(host: String, port: Int, timeout: TimeInterval = 2.5, bypassTunnel: Bool = false) async -> Int? {
        var trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        guard !trimmed.isEmpty, (1...65535).contains(port) else { return nil }

        let systemAddresses = await resolveAddresses(host: trimmed)
        let sawFakeIP = systemAddresses.contains(where: isFakeIP)
        var realAddresses = systemAddresses.filter { !isFakeIP($0) }

        if realAddresses.isEmpty && (sawFakeIP || bypassTunnel) {
            realAddresses = await resolveViaDoH(host: trimmed)
        }

        // 若系统解析已给出 FakeIP 或当前正处于代理隧道中，却拿不到任何真实 IP，严禁回退连接域名/TUN 制造假延迟
        if realAddresses.isEmpty {
            return nil
        }

        let targets = Array(realAddresses.prefix(2))
        if bypassTunnel {
            switch await connectSequential(targets: targets, port: port, timeout: min(timeout, 2.2), bypassTunnel: true) {
            case .success(let ms): return ms
            case .timeout, .pathUnavailable: return nil
            }
        }
        switch await connectSequential(targets: targets, port: port, timeout: timeout, bypassTunnel: false) {
        case .success(let ms): return ms
        case .timeout, .pathUnavailable: return nil
        }
    }

    /// 按解析顺序逐个 IP 建连，首个成功即返回。
    private static func connectSequential(targets: [String], port: Int, timeout: TimeInterval, bypassTunnel: Bool) async -> ConnectOutcome {
        var sawTimeout = false
        for target in targets {
            if Task.isCancelled { return .timeout }
            let boundIndices: [UInt32?]
            if bypassTunnel {
                let family = target.contains(":") ? Int32(AF_INET6) : Int32(AF_INET)
                let physical = activePhysicalInterfaceIndices(family: family)
                if physical.isEmpty {
                    continue
                }
                // 优先尝试 Wi-Fi en0，无外网或失败时回退第二张物理网卡（如蜂窝 pdp_ip0）
                boundIndices = Array(physical.prefix(2)).map { Optional($0) }
            } else {
                boundIndices = [nil]
            }

            for ifIndex in boundIndices {
                switch await connectTCPWithSocket(ip: target, port: port, timeout: timeout, boundInterfaceIndex: ifIndex) {
                case .success(let ms):
                    return .success(ms)
                case .timeout:
                    sawTimeout = true
                case .pathUnavailable:
                    break
                }
                if Task.isCancelled { return .timeout }
            }
        }
        return sawTimeout ? .timeout : .pathUnavailable
    }

    /// sing-box FakeIP 默认段 198.18.0.0/15（v6 fc00::/18）
    private static func isFakeIP(_ ip: String) -> Bool {
        if ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") { return true }
        return ip.lowercased().hasPrefix("fc00:")
    }

    /// DoH 解析真实 A 记录（阿里 DNS 优先，失败时回退 Cloudflare DoH）
    private static func resolveViaDoH(host: String) async -> [String] {
        for base in ["https://223.5.5.5/dns-query", "https://1.1.1.1/dns-query"] {
            var components = URLComponents(string: base)
            components?.queryItems = [URLQueryItem(name: "name", value: host), URLQueryItem(name: "type", value: "A")]
            guard let url = components?.url else { continue }
            var request = URLRequest(url: url, timeoutInterval: 2.5)
            request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let answers = object["Answer"] as? [[String: Any]] else {
                continue
            }
            let ips = answers.compactMap { answer -> String? in
                guard (answer["type"] as? Int) == 1,
                      let ip = answer["data"] as? String,
                      !isFakeIP(ip) else { return nil }
                return ip
            }
            if !ips.isEmpty {
                return ips
            }
        }
        return []
    }

    /// getaddrinfo 解析域名为 IP 列表（不计时）；IP 字面量原样返回。阻塞调用放全局队列。
    private static func resolveAddresses(host: String) async -> [String] {
        var v4 = in_addr(); var v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1 {
            return [host]
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_STREAM
                var result: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else {
                    continuation.resume(returning: [])
                    return
                }
                defer { freeaddrinfo(first) }
                var addresses: [String] = []
                var seen = Set<String>()
                var cursor: UnsafeMutablePointer<addrinfo>? = first
                while let current = cursor {
                    if let addr = current.pointee.ai_addr {
                        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                        var ok = false
                        if current.pointee.ai_family == AF_INET {
                            var sin = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee
                            ok = inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(buffer.count)) != nil
                        } else if current.pointee.ai_family == AF_INET6 {
                            var sin6 = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in6.self).pointee
                            ok = inet_ntop(AF_INET6, &sin6.sin6_addr, &buffer, socklen_t(buffer.count)) != nil
                        }
                        if ok {
                            let ip = String(cString: buffer)
                            if seen.insert(ip).inserted { addresses.append(ip) }
                        }
                    }
                    cursor = current.pointee.ai_next
                }
                continuation.resume(returning: addresses)
            }
        }
    }

    /// 枚举当前活跃物理网卡索引（优先 en0 / en* Wi-Fi 或有线，其次 pdp_ip* 蜂窝），过滤 utun/ipsec/lo。
    private static func activePhysicalInterfaceIndices(family: Int32) -> [UInt32] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(first) }

        var wifiOrEth: [UInt32] = []
        var cellular: [UInt32] = []
        var seen = Set<UInt32>()

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let cName = current.pointee.ifa_name,
                  let sa = current.pointee.ifa_addr else { continue }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0 else { continue }
            guard Int32(sa.pointee.sa_family) == family else { continue }

            let name = String(cString: cName)
            if name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("lo")
                || name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("bridge") || name.hasPrefix("anpi") {
                continue
            }

            // 忽略链路本地地址（fe80:: / 169.254.x.x）以避免选到无外网路由的接口
            if family == AF_INET {
                let sin = UnsafeRawPointer(sa).assumingMemoryBound(to: sockaddr_in.self).pointee
                let addrHostOrder = UInt32(bigEndian: sin.sin_addr.s_addr)
                if (addrHostOrder & 0xFFFF0000) == 0xA9FE0000 { continue }
            } else if family == AF_INET6 {
                var sin6 = UnsafeRawPointer(sa).assumingMemoryBound(to: sockaddr_in6.self).pointee
                let isLinkLocal = withUnsafeBytes(of: &sin6.sin6_addr) { raw -> Bool in
                    raw.count >= 2 && raw[0] == 0xFE && (raw[1] & 0xC0) == 0x80
                }
                if isLinkLocal { continue }
            }

            let idx = if_nametoindex(cName)
            guard idx > 0, seen.insert(idx).inserted else { continue }
            if name == "en0" {
                wifiOrEth.insert(idx, at: 0)
            } else if name.hasPrefix("en") {
                wifiOrEth.append(idx)
            } else if name.hasPrefix("pdp_ip") {
                cellular.append(idx)
            }
        }
        return wifiOrEth + cellular
    }

    /// 使用非阻塞 BSD Socket 测量纯 TCP 三次握手 RTT（支持通过 IP_BOUND_IF / IPV6_BOUND_IF 物理接口直连）
    private static func connectTCPWithSocket(
        ip: String,
        port: Int,
        timeout: TimeInterval,
        boundInterfaceIndex: UInt32?
    ) async -> ConnectOutcome {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let isIPv6 = ip.contains(":")
                let family: Int32 = isIPv6 ? AF_INET6 : AF_INET
                let sock = socket(family, SOCK_STREAM, IPPROTO_TCP)
                guard sock >= 0 else {
                    continuation.resume(returning: .pathUnavailable)
                    return
                }
                defer { Darwin.close(sock) }

                // 关闭 SIGPIPE 并在必要时绑定物理出接口（绕过 utun 默认路由）
                var noSigPipe: Int32 = 1
                _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

                if let ifIdx = boundInterfaceIndex, ifIdx > 0 {
                    var bound = CInt(ifIdx)
                    let level = isIPv6 ? IPPROTO_IPV6 : IPPROTO_IP
                    let option = isIPv6 ? IPV6_BOUND_IF : IP_BOUND_IF
                    if setsockopt(sock, level, option, &bound, socklen_t(MemoryLayout<CInt>.size)) != 0 {
                        continuation.resume(returning: .pathUnavailable)
                        return
                    }
                }

                let flags = fcntl(sock, F_GETFL, 0)
                if flags >= 0 {
                    _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
                }

                let startNs = DispatchTime.now().uptimeNanoseconds
                var connectRes: Int32 = -1
                if isIPv6 {
                    var addr6 = sockaddr_in6()
                    addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                    addr6.sin6_family = sa_family_t(AF_INET6)
                    addr6.sin6_port = UInt16(port).bigEndian
                    guard inet_pton(AF_INET6, ip, &addr6.sin6_addr) == 1 else {
                        continuation.resume(returning: .timeout)
                        return
                    }
                    connectRes = withUnsafePointer(to: &addr6) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                            Darwin.connect(sock, saPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
                        }
                    }
                } else {
                    var addr4 = sockaddr_in()
                    addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    addr4.sin_family = sa_family_t(AF_INET)
                    addr4.sin_port = UInt16(port).bigEndian
                    guard inet_pton(AF_INET, ip, &addr4.sin_addr) == 1 else {
                        continuation.resume(returning: .timeout)
                        return
                    }
                    connectRes = withUnsafePointer(to: &addr4) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                            Darwin.connect(sock, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }

                if connectRes == 0 {
                    let elapsedMs = max(1, Int((DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000))
                    continuation.resume(returning: .success(elapsedMs))
                    return
                }

                let firstErrno = errno
                if firstErrno == ENETUNREACH || firstErrno == EHOSTUNREACH || firstErrno == EADDRNOTAVAIL {
                    continuation.resume(returning: .pathUnavailable)
                    return
                }
                guard firstErrno == EINPROGRESS else {
                    continuation.resume(returning: .timeout)
                    return
                }

                let deadlineMs = Int(max(200, timeout * 1000))
                var remainingMs = deadlineMs
                while remainingMs > 0 {
                    if Task.isCancelled {
                        continuation.resume(returning: .timeout)
                        return
                    }
                    let sliceMs = Int32(min(remainingMs, 150))
                    var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                    let pollRes = poll(&pfd, 1, sliceMs)
                    if pollRes > 0 {
                        var soError: Int32 = 0
                        var len = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len) == 0, soError == 0 {
                            let elapsedMs = max(1, Int((DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000))
                            continuation.resume(returning: .success(elapsedMs))
                        } else {
                            continuation.resume(returning: .timeout)
                        }
                        return
                    } else if pollRes < 0 && errno != EINTR {
                        continuation.resume(returning: .timeout)
                        return
                    }
                    remainingMs -= Int(sliceMs)
                }
                continuation.resume(returning: .timeout)
            }
        }
    }

    /// 单节点第一延迟探测。
    public static func probeNode(_ node: ProxyNode, bypassTunnel: Bool = false) async -> ProxyLatencyResult {
        if node.protocolType == .hysteria2 || node.protocolType == .tuic {
            return .unsupportedUDP
        }
        if let ms = await measureTCPConnect(host: node.server, port: node.port, bypassTunnel: bypassTunnel) {
            return .success(ms)
        }
        return .timeout
    }

    /// 并发/顺序批量测速（逐节点回调增量回填）。
    public static func testNodes(
        _ nodes: [ProxyNode],
        maxConcurrency: Int = 6,
        bypassTunnel: Bool = false,
        onResult: (@Sendable (String, ProxyLatencyResult) -> Void)? = nil
    ) async -> [String: ProxyLatencyResult] {
        var results: [String: ProxyLatencyResult] = [:]
        let limit = max(1, maxConcurrency)
        var iterator = nodes.makeIterator()

        await withTaskGroup(of: (String, ProxyLatencyResult).self) { group in
            for _ in 0..<limit {
                guard let node = iterator.next() else { break }
                group.addTask {
                    let res = await probeNode(node, bypassTunnel: bypassTunnel)
                    return (node.id, res)
                }
            }
            while let (id, res) = await group.next() {
                results[id] = res
                onResult?(id, res)
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let nextNode = iterator.next() {
                    group.addTask {
                        let res = await probeNode(nextNode, bypassTunnel: bypassTunnel)
                        return (nextNode.id, res)
                    }
                }
            }
        }
        return results
    }
}

// MARK: - 第二延迟（QX 式经节点测速）

/// 第二延迟结果：unavailable 表示 clash_api 不可达（VPN 未连接/旧配置），与节点超时区分，
/// UI 不得拿第一延迟冒充。
public enum ProxyURLTestResult: Sendable {
    case success(Int)
    case timeout
    case unavailable
}

extension ProxyLatencyTester {
    /// QX server_check_url 同类端点：经节点请求拿到 HTTP 响应的总时间
    /// sing-box 内置默认端点；注意 sing-box 会丢弃 http:// 测试 URL 回退此默认，
    /// 故右值是 https 冷连接全程（含节点握手+目标 TLS），约为左值 3-5 倍属正常口径。
    public static let urlTestCheckURL = "https://www.gstatic.com/generate_204"

    /// 探测 clash_api 是否可用（旧版运行中配置无 clash_api 时返回 false）
    public static func clashAPIAvailable(secret: String) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(ProxySharedConstants.clashAPIPort)/version") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 2)
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return true
    }

    /// 经 sing-box clash_api 对单个 outbound 测延迟：GET /proxies/{tag}/delay，
    /// 内核在该 outbound 上请求测试网址并返回总毫秒，不切换 selector。
    public static func measureURLTest(nodeID: String, secret: String, timeoutMs: Int = 5000) async -> ProxyURLTestResult {
        let tag = ProxySharedConstants.nodeOutboundTag(nodeID: nodeID)
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = ProxySharedConstants.clashAPIPort
        components.path = "/proxies/\(tag)/delay"
        components.queryItems = [
            URLQueryItem(name: "url", value: urlTestCheckURL),
            URLQueryItem(name: "timeout", value: String(timeoutMs))
        ]
        guard let url = components.url else { return .unavailable }
        var request = URLRequest(url: url, timeoutInterval: TimeInterval(timeoutMs) / 1000 + 2)
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .unavailable }
            if http.statusCode == 200,
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let delay = object["delay"] as? Int {
                return .success(max(1, delay))
            }
            // 404=outbound 不在运行配置中（新增节点未重载），其余多为节点请求超时
            return http.statusCode == 404 ? .unavailable : .timeout
        } catch is CancellationError {
            return .timeout
        } catch {
            return .unavailable
        }
    }

    /// 顺序批量第二延迟（兜底直连通道），逐节点回调增量回填；UDP 节点同样可测。
    public static func testNodesURLTest(
        _ nodes: [ProxyNode],
        secret: String,
        maxConcurrency: Int = 1,
        onResult: (@Sendable (String, ProxyURLTestResult) -> Void)? = nil
    ) async -> [String: ProxyURLTestResult] {
        var results: [String: ProxyURLTestResult] = [:]
        for node in nodes {
            if Task.isCancelled { break }
            let result = await measureURLTest(nodeID: node.id, secret: secret)
            results[node.id] = result
            onResult?(node.id, result)
        }
        return results
    }
}
