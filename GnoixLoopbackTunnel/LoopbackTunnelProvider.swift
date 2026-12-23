import Darwin
import Foundation
import NetworkExtension

/// Gnoix 内置本地回环 Packet Tunnel Provider。
///
/// 在本机创建 10.7.0.2 的 utun 虚拟网卡并将 10.7.0.1/32 流量引入隧道，
/// 通过互换 IPv4 数据包的源地址与目的地址（10.7.0.2 ⇄ 10.7.0.1）将发往 10.7.0.1 的请求真实反射回本机内核，
/// 从而支持 lockdownd (62078) / remoted (49152) 完成真实 TCP 握手；
/// 不承载任何外部网络流量，不做 DNS 劫持，也不接管默认路由。
final class LoopbackTunnelProvider: NEPacketTunnelProvider {
    private let stateLock = NSLock()
    private var _isRunning = false
    private var isRunning: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _isRunning
        }
        set {
            stateLock.lock()
            _isRunning = newValue
            stateLock.unlock()
        }
    }
    private let localIPBytes: [UInt8] = [10, 7, 0, 2]
    private let peerIPBytes: [UInt8] = [10, 7, 0, 1]

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        // 使用与反射目标 10.7.0.1 不同的保留地址，避免内核 scoped route 将 10.7.0.1 排除出隧道
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")

        let ipv4 = NEIPv4Settings(addresses: ["10.7.0.2"], subnetMasks: ["255.255.255.0"])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: "10.7.0.1", subnetMask: "255.255.255.255")]
        settings.ipv4Settings = ipv4
        settings.mtu = 1500

        setTunnelNetworkSettings(settings) { [weak self] error in
            if error == nil, let self {
                self.isRunning = true
                self.reflectPackets()
            }
            completionHandler(error)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        isRunning = false
        completionHandler()
    }

    private func reflectPackets() {
        guard isRunning else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self, self.isRunning else { return }
            if packets.isEmpty {
                // 系统挂起恢复或网络切换时偶发空回调，不能中止递归读包，否则 10.7.0.1 反射会永久失联。
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.reflectPackets()
                }
                return
            }

            var outPackets: [Data] = []
            var outProtocols: [NSNumber] = []

            autoreleasepool {
                outPackets.reserveCapacity(packets.count)
                outProtocols.reserveCapacity(packets.count)

                for (index, packet) in packets.enumerated() where index < protocols.count {
                    let proto = protocols[index]
                    guard proto.int32Value == AF_INET, packet.count >= 20 else { continue }

                    let version = packet[0] >> 4
                    let headerLength = Int(packet[0] & 0x0F) * 4
                    guard version == 4, headerLength >= 20, headerLength <= packet.count else { continue }

                    // 仅反射本机 10.7.0.2 -> 10.7.0.1 的 IPv4 数据包，忽略广播/组播等噪声流量
                    guard packet[12] == self.localIPBytes[0],
                          packet[13] == self.localIPBytes[1],
                          packet[14] == self.localIPBytes[2],
                          packet[15] == self.localIPBytes[3],
                          packet[16] == self.peerIPBytes[0],
                          packet[17] == self.peerIPBytes[1],
                          packet[18] == self.peerIPBytes[2],
                          packet[19] == self.peerIPBytes[3] else {
                        continue
                    }

                    // 互换 src (12...15) 与 dst (16...19)；16 位反码求和满足交换律，IPv4/TCP/UDP 校验和无需重算
                    var reflected = packet
                    for offset in 0..<4 {
                        let tmp = reflected[12 + offset]
                        reflected[12 + offset] = reflected[16 + offset]
                        reflected[16 + offset] = tmp
                    }

                    outPackets.append(reflected)
                    outProtocols.append(proto)
                }
            }

            if !outPackets.isEmpty {
                self.packetFlow.writePackets(outPackets, withProtocols: outProtocols)
            }
            self.reflectPackets()
        }
    }
}
