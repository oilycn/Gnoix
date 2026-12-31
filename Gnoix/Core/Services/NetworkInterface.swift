//
//  NetworkInterface.swift
//  Gnoix
//
//  统一的 IPv4 网卡探测工具。
//  之前项目里有 6 处各自实现的 getifaddrs 遍历，过滤规则与地址有效性判断略有出入，
//  这里收敛成一份，所有调用方共享同一套规则。
//

import Foundation
import Darwin

enum NetworkInterface {

    struct Entry {
        let name: String
        let address: String
        let isUp: Bool
        let isRunning: Bool
        let isPointToPoint: Bool
        let prefixLength: Int

        var isActive: Bool { isUp && isRunning }

        /// 回环、链路本地（USB NCM）地址不算有效局域网地址
        var isUsableLANAddress: Bool {
            !address.isEmpty
                && address != "0.0.0.0"
                && !address.hasPrefix("127.")
                && !address.hasPrefix("169.254.")
        }

        /// 蜂窝 / 隧道 / 回环接口
        var isVirtualOrCellular: Bool {
            name.hasPrefix("lo")
                || name.hasPrefix("utun")
                || name.hasPrefix("ipsec")
                || name.hasPrefix("pdp_ip")
        }
    }

    /// 枚举所有 IPv4 接口，保持系统返回顺序
    static func ipv4Entries() -> [Entry] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var result: [Entry] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }

            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(MemoryLayout<sockaddr_in>.size)
            guard getnameinfo(addr, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }

            let flags = Int32(current.pointee.ifa_flags)
            let prefixLength: Int = {
                guard let maskPtr = current.pointee.ifa_netmask,
                      maskPtr.pointee.sa_family == sa_family_t(AF_INET) else { return 0 }
                return maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    Int(UInt32(sin.pointee.sin_addr.s_addr).nonzeroBitCount)
                }
            }()
            result.append(Entry(
                name: String(cString: current.pointee.ifa_name),
                address: String(cString: host),
                isUp: (flags & IFF_UP) != 0,
                isRunning: (flags & IFF_RUNNING) != 0,
                isPointToPoint: (flags & IFF_POINTOPOINT) != 0,
                prefixLength: prefixLength
            ))
        }
        return result
    }

    /// 有效局域网地址（排除回环、链路本地、蜂窝与隧道接口）
    static func lanIPv4Entries() -> [Entry] {
        ipv4Entries().filter { $0.isUsableLANAddress && !$0.isVirtualOrCellular }
    }

    /// 免 VPN 本机直连（IPv4-mapped IPv6 ::ffff:<ip>:62078）候选接口：
    /// 仅保留活跃的非点对点 IPv4 接口，按 Wi-Fi (en0) -> 个人热点 (bridge*) -> 其他 en* -> 其余接口排序。
    static func directLockdownCandidates() -> [Entry] {
        let excludedPrefixes = ["awdl", "llw", "anpi", "ap"]
        let filtered = ipv4Entries().filter { entry in
            entry.isActive
                && entry.isUsableLANAddress
                && !entry.isVirtualOrCellular
                && !entry.isPointToPoint
                && !excludedPrefixes.contains(where: { entry.name.hasPrefix($0) })
        }
        return filtered.sorted { lhs, rhs in
            let lRank = directCandidateRank(lhs.name)
            let rRank = directCandidateRank(rhs.name)
            if lRank != rRank { return lRank < rRank }
            return lhs.name < rhs.name
        }
    }

    private static func directCandidateRank(_ name: String) -> Int {
        if name == "en0" { return 0 }
        if name.hasPrefix("bridge") { return 1 }
        if name.hasPrefix("en") { return 2 }
        return 3
    }

    /// en0 优先，其次任意有效局域网接口
    static func primaryLANIPv4() -> String? {
        let entries = lanIPv4Entries()
        return entries.first(where: { $0.name.hasPrefix("en0") })?.address ?? entries.first?.address
    }

    /// 物理 Wi-Fi 网卡 en0 是否已连入局域网并拿到有效 IPv4
    static func isWiFiActive() -> Bool {
        ipv4Entries().contains {
            $0.name == "en0" && $0.isActive && $0.isUsableLANAddress
        }
    }

    /// 底层物理蜂窝网卡（pdp_ip*）是否处于活跃且持有有效非链路本地 IPv4 / IPv6 地址（兼容纯 IPv6 5G）。
    /// 注意：iOS 上 VoLTE/IMS 专用副网卡可能也以 pdp_ip* 出现，因此上层应优先结合 NWPathMonitor(requiredInterfaceType: .cellular)。
    static func isCellularInterfaceActive() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }

            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("pdp_ip") else { continue }

            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0,
                  let addr = current.pointee.ifa_addr else { continue }

            let family = addr.pointee.sa_family
            guard family == sa_family_t(AF_INET) || family == sa_family_t(AF_INET6) else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(family == sa_family_t(AF_INET)
                                ? MemoryLayout<sockaddr_in>.size
                                : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(addr, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }

            let ip = String(cString: host).lowercased()
            if family == sa_family_t(AF_INET) {
                if !ip.isEmpty && ip != "0.0.0.0" && !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                    return true
                }
            } else {
                // 排除 IPv6 环回、未指定与链路本地 fe80::
                if !ip.isEmpty && !ip.hasPrefix("fe80:") && ip != "::1" && ip != "::" {
                    return true
                }
            }
        }
        return false
    }

    /// 已启用的 utun 虚拟网卡（VPN），优先返回 10.7.* 网段
    static func activeUtunIPv4() -> Entry? {
        let candidates = ipv4Entries().filter {
            $0.name.hasPrefix("utun") && ($0.isUp || $0.isRunning) && !$0.address.isEmpty
        }
        return candidates.first(where: { $0.address.hasPrefix("10.7.") }) ?? candidates.first
    }
}
