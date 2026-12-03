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
            result.append(Entry(
                name: String(cString: current.pointee.ifa_name),
                address: String(cString: host),
                isUp: (flags & IFF_UP) != 0,
                isRunning: (flags & IFF_RUNNING) != 0
            ))
        }
        return result
    }

    /// 有效局域网地址（排除回环、链路本地、蜂窝与隧道接口）
    static func lanIPv4Entries() -> [Entry] {
        ipv4Entries().filter { $0.isUsableLANAddress && !$0.isVirtualOrCellular }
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

    /// 已启用的 utun 虚拟网卡（VPN），优先返回 10.7.* 网段
    static func activeUtunIPv4() -> Entry? {
        let candidates = ipv4Entries().filter {
            $0.name.hasPrefix("utun") && ($0.isUp || $0.isRunning) && !$0.address.isEmpty
        }
        return candidates.first(where: { $0.address.hasPrefix("10.7.") }) ?? candidates.first
    }
}
