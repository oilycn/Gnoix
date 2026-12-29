import Foundation
import Combine
import SwiftUI
import NetworkExtension
import GnoixPluginKit

/// 宿主内置的极薄纯回环兜底控制器。
///
/// 当用户未安装 `ProxyVPNPlugin` 动态插件但宿主已内嵌 `GnoixProxyTunnel.appex` 时，
/// 仍可直接驱动 `10.7.0.1` 纯回环隧道，无需在宿主携带 Clash/SingBox 解析与代理 UI。
@MainActor
public final class ProxyVPNLoopbackFallback: ObservableObject, GnoixProxyVPNProviding {
    public static let shared = ProxyVPNLoopbackFallback()

    @Published public private(set) var connectionStatus: NEVPNStatus = .disconnected
    @Published public private(set) var isEnabled: Bool = false
    @Published public private(set) var isBusy: Bool = false
    @Published public private(set) var lastError: String? = nil

    public var isLoopbackMode: Bool { true }

    public var statusDisplayText: String {
        if isBusy { return "正在切换..." }
        switch connectionStatus {
        case .connected: return "仅回环已连接"
        case .connecting: return "连接中..."
        case .reasserting: return "重连中..."
        case .disconnecting: return "断开中..."
        case .disconnected, .invalid: return "未连接"
        @unknown default: return isEnabled ? "仅回环已连接" : "未连接"
        }
    }

    public var stateChangedPublisher: AnyPublisher<Void, Never> {
        Publishers.Merge4(
            $connectionStatus.map { _ in () },
            $isEnabled.map { _ in () },
            $isBusy.map { _ in () },
            $lastError.map { _ in () }
        ).eraseToAnyPublisher()
    }

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    private var stateGeneration: UInt64 = 0

    private init() {
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let mgr = self.manager else { return }
                self.apply(status: mgr.connection.status)
                LoopbackVPNManager.shared.refreshStatus()
            }
        }
        refreshVPNStatus()
    }

    public func makeHomeView(showsCloseButton: Bool) -> AnyView? {
        nil
    }

    public func refreshVPNStatus() {
        guard !isBusy else { return }
        stateGeneration &+= 1
        let gen = stateGeneration
        Task { [weak self] in
            guard let self else { return }
            guard let managers = try? await Self.loadAllManagers() else { return }
            guard gen == self.stateGeneration, !self.isBusy else { return }
            let matched = self.matchManager(in: managers)
            self.manager = matched
            self.apply(status: matched?.connection.status ?? .disconnected)
            LoopbackVPNManager.shared.refreshStatus()
        }
    }

    public func startLoopbackOnlyIfNeeded() async {
        let eligibility = ProxyVPNEligibility.shared
        eligibility.refresh()
        guard eligibility.isAvailable else {
            lastError = eligibility.unavailableReason ?? "当前签名不支持内置 VPN"
            return
        }
        if isEnabled || isBusy { return }
        stateGeneration &+= 1
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        if manager?.connection.status == .disconnecting {
            for _ in 0..<20 {
                guard manager?.connection.status == .disconnecting else { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if manager?.connection.status == .disconnecting {
                lastError = "回环 VPN 正在断开中，请稍后再试"
                return
            }
        }

        do {
            let managers = try await Self.loadAllManagers()
            let target = matchManager(in: managers) ?? NETunnelProviderManager()
            if target.connection.status == .disconnecting {
                for _ in 0..<20 {
                    guard target.connection.status == .disconnecting else { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                if target.connection.status == .disconnecting {
                    self.manager = target
                    lastError = "回环 VPN 正在断开中，请稍后再试"
                    apply(status: target.connection.status)
                    return
                }
            }
            let proto = (target.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
            let extBundleID = eligibility.extensionBundleIdentifier
            proto.providerBundleIdentifier = extBundleID
            proto.serverAddress = "10.7.0.1"

            let configJSON = Self.minimalLoopbackConfigJSON()
            var providerConfig: [String: Any] = [
                "role": ProxySharedConstants.providerRole,
                ProxySharedConstants.providerConfigModeKey: "loopback",
                ProxySharedConstants.providerConfigNodeNameKey: "仅回环",
                ProxySharedConstants.providerConfigJSONKey: configJSON
            ]
            if let groupID = eligibility.resolvedAppGroupID {
                providerConfig[ProxySharedConstants.providerConfigAppGroupKey] = groupID
            }
            proto.providerConfiguration = providerConfig
            target.protocolConfiguration = proto
            target.localizedDescription = ProxySharedConstants.vpnDisplayName
            target.isEnabled = true
            target.isOnDemandEnabled = false

            try await Self.savePreferences(target)
            try await Self.loadPreferences(target)
            self.manager = target
            let options: [String: NSObject] = [
                ProxySharedConstants.providerConfigModeKey: "loopback" as NSString,
                ProxySharedConstants.providerConfigNodeNameKey: "仅回环" as NSString,
                ProxySharedConstants.providerConfigJSONKey: configJSON as NSString
            ]
            try target.connection.startVPNTunnel(options: options)
            apply(status: target.connection.status)
            LoopbackVPNManager.shared.refreshStatus()
        } catch {
            lastError = ProxyLogRedactor.redact("开启回环 VPN 失败：\(error.localizedDescription)")
            apply(status: manager?.connection.status ?? .disconnected)
        }
    }

    public func stop() async {
        guard !isBusy else { return }
        stateGeneration &+= 1
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        if manager == nil, let managers = try? await Self.loadAllManagers() {
            manager = matchManager(in: managers)
        }
        guard let target = manager else {
            apply(status: .disconnected)
            return
        }
        target.connection.stopVPNTunnel()
        target.isEnabled = false
        target.isOnDemandEnabled = false
        try? await Self.savePreferences(target)
        apply(status: target.connection.status)
        LoopbackVPNManager.shared.refreshStatus()
    }

    public func stopAndWaitUntilDisconnected(timeout: TimeInterval = 3.0) async -> Bool {
        if manager == nil, let managers = try? await Self.loadAllManagers() {
            manager = matchManager(in: managers)
        }
        guard let target = manager else {
            apply(status: .disconnected)
            return false
        }
        let status = target.connection.status
        let shouldStop = isEnabled
            || status == .connected
            || status == .connecting
            || status == .reasserting
            || status == .disconnecting
        guard shouldStop else {
            apply(status: status)
            return false
        }
        if status != .disconnecting {
            target.connection.stopVPNTunnel()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let cur = target.connection.status
            if cur == .disconnected || cur == .invalid {
                apply(status: cur)
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let finalStatus = target.connection.status
        apply(status: finalStatus)
        if finalStatus == .disconnected || finalStatus == .invalid {
            return true
        }
        NSLog("[ProxyVPNLoopbackFallback] ⚠️ 等待回环 VPN 断开超时 (status=%ld)", Int(finalStatus.rawValue))
        return false
    }

    private func apply(status: NEVPNStatus) {
        if connectionStatus != status { connectionStatus = status }
        let active = (status == .connected || status == .connecting || status == .reasserting)
        if isEnabled != active { isEnabled = active }
    }

    private func matchManager(in managers: [NETunnelProviderManager]) -> NETunnelProviderManager? {
        let extBundleID = ProxyVPNEligibility.shared.extensionBundleIdentifier
        // 仅严格匹配 providerBundleIdentifier，禁止按显示名称模糊兜底，避免误改写同名他人 VPN 配置
        return managers.first { mgr in
            guard let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol else { return false }
            return proto.providerBundleIdentifier == extBundleID
        }
    }

    /// 最小化纯回环 sing-box 配置：仅建立 10.7.0.1 TUN 与直连出口，不依赖任何代理节点或规则集。
    private static func minimalLoopbackConfigJSON() -> String {
        let config: [String: Any] = [
            "log": ["disabled": false, "level": "warn", "timestamp": true],
            "inbounds": [[
                "type": "tun",
                "tag": "tun-in",
                "interface_name": "utun-gnoix",
                "address": ["10.7.0.1/30"],
                "mtu": 1400,
                "auto_route": true,
                "strict_route": false,
                "stack": "system"
            ]],
            "outbounds": [
                ["type": "direct", "tag": "direct"]
            ],
            "route": [
                "final": "direct",
                "auto_detect_interface": true
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }

    private static func loadAllManagers() async throws -> [NETunnelProviderManager] {
        try await withCheckedThrowingContinuation { continuation in
            NETunnelProviderManager.loadAllFromPreferences { managers, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: managers ?? [])
                }
            }
        }
    }

    private static func savePreferences(_ manager: NETunnelProviderManager) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.saveToPreferences { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private static func loadPreferences(_ manager: NETunnelProviderManager) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.loadFromPreferences { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}
