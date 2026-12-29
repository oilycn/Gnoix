import Foundation
import Combine
import NetworkExtension
import GnoixPluginKit

/// Gnoix 内置回环 VPN 管理器（Network Extension Packet Tunnel）。
///
/// 开启条件（硬性门禁）：
/// - 当前运行中的 Gnoix 宿主必须由「含 VPN / Network Extension（packet-tunnel-provider）权限」的分发证书或描述文件签名；
/// - 若已导入独立 P12 证书，该证书的描述文件同样必须包含该 VPN 权限；
/// - 安装包内必须内嵌 `GnoixLoopbackTunnel.appex`，且其描述文件（若存在）必须含 VPN 权限。
/// 不满足条件时开关禁用，只允许继续使用外部 LocalDevVPN / WireGuard / 软路由回环。
@MainActor
public final class BuiltInLoopbackVPNManager: ObservableObject {
    public static let shared = BuiltInLoopbackVPNManager()

    private static let providerDisplayName = "Gnoix 内置回环 VPN"
    private static let extensionBundleName = "GnoixLoopbackTunnel.appex"

    @Published public private(set) var isEnabled: Bool = false
    @Published public private(set) var isBusy: Bool = false
    @Published public private(set) var lastError: String? = nil
    @Published public private(set) var hostProfileAuthorized: Bool = false
    @Published public private(set) var customCertAuthorized: Bool = false
    @Published public private(set) var extensionPresent: Bool = false
    @Published public private(set) var extensionProfileAuthorized: Bool = true

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    private var unifiedCancellables = Set<AnyCancellable>()
    private var stateGeneration: UInt64 = 0

    /// 当存在统一代理+回环扩展（GnoixProxyTunnel.appex）时，回环与代理共用同一个 VPN 扩展和系统配置，不再单独拉起旧回环扩展。
    private var usesUnifiedVPN: Bool {
        ProxyVPNEligibility.shared.extensionPresent
    }

    private init() {
        setupUnifiedObservers()
        refreshEligibility()
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleStatusDidChange()
            }
        }
        refreshStatus()
    }

    private func setupUnifiedObservers() {
        let proxy = GnoixProxyVPNRegistry.shared
        let eligibility = ProxyVPNEligibility.shared

        proxy.$isEnabled.sink { [weak self] enabled in
            guard let self, self.usesUnifiedVPN else { return }
            if self.isEnabled != enabled { self.isEnabled = enabled }
        }.store(in: &unifiedCancellables)

        proxy.$isBusy.sink { [weak self] busy in
            guard let self, self.usesUnifiedVPN else { return }
            if self.isBusy != busy { self.isBusy = busy }
        }.store(in: &unifiedCancellables)

        proxy.$lastError.sink { [weak self] err in
            guard let self, self.usesUnifiedVPN else { return }
            if self.lastError != err { self.lastError = err }
        }.store(in: &unifiedCancellables)

        eligibility.$isAvailable.sink { [weak self] available in
            guard let self, self.usesUnifiedVPN else { return }
            if self.extensionPresent != eligibility.extensionPresent {
                self.extensionPresent = eligibility.extensionPresent
            }
            if self.hostProfileAuthorized != eligibility.hostHasVPNEntitlement {
                self.hostProfileAuthorized = eligibility.hostHasVPNEntitlement
            }
            if self.extensionProfileAuthorized != eligibility.extensionHasVPNEntitlement {
                self.extensionProfileAuthorized = eligibility.extensionHasVPNEntitlement
            }
            if !available && self.isEnabled && !self.isBusy {
                Task { await GnoixProxyVPNRegistry.shared.stop() }
            }
        }.store(in: &unifiedCancellables)
    }

    /// 是否允许开启内置回环：仅取决于当前运行的 Gnoix 宿主与内置 VPN 扩展是否含 VPN 权限。
    public var canEnable: Bool {
        if usesUnifiedVPN {
            return ProxyVPNEligibility.shared.isAvailable
        }
        return hostProfileAuthorized && extensionPresent && extensionProfileAuthorized
    }

    public var disabledReason: String? {
        if isEnabled { return nil }
        if usesUnifiedVPN {
            return ProxyVPNEligibility.shared.unavailableReason
        }
        if !extensionPresent {
            return "当前安装包缺少内置 VPN 扩展组件（\(Self.extensionBundleName)），无法开启内置回环"
        }
        if !hostProfileAuthorized {
            if customCertAuthorized {
                return "已导入含 VPN 权限的描述文件，但当前运行的 Gnoix 宿主未由含 VPN 权限的证书签名；需使用该证书重新签名安装宿主后才能开启"
            }
            return "当前宿主签名未包含 VPN（Network Extension / packet-tunnel-provider）权限；内置回环仅支持使用含 VPN 权限的证书安装的版本，当前请继续使用外部 LocalDevVPN / WireGuard"
        }
        if !extensionProfileAuthorized {
            return "内置回环扩展缺少 VPN 权限签名，请使用同一含 Network Extension 权限的描述文件重新签名扩展组件"
        }
        return nil
    }

    /// 重新检测宿主 / 独立证书 / 扩展的 VPN 权限。
    public func refreshEligibility() {
        ProxyVPNEligibility.shared.refresh()
        if usesUnifiedVPN {
            let e = ProxyVPNEligibility.shared
            if extensionPresent != e.extensionPresent { extensionPresent = e.extensionPresent }
            if hostProfileAuthorized != e.hostHasVPNEntitlement { hostProfileAuthorized = e.hostHasVPNEntitlement }
            if extensionProfileAuthorized != e.extensionHasVPNEntitlement { extensionProfileAuthorized = e.extensionHasVPNEntitlement }
            let nextEnabled = GnoixProxyVPNRegistry.shared.isEnabled
            if isEnabled != nextEnabled { isEnabled = nextEnabled }
            return
        }
        hostProfileAuthorized = Self.hostProfileHasVPNEntitlement()
        customCertAuthorized = SigningEngine.shared.getCustomCertificateProvisionEntitlements()
            .map { Self.entitlementsHaveVPNPermission($0) } ?? false
        extensionPresent = Self.loopbackExtensionURL != nil
        if let extProfileURL = Self.loopbackExtensionProfileURL {
            if let ent = Self.profileEntitlements(at: extProfileURL) {
                extensionProfileAuthorized = Self.entitlementsHaveVPNPermission(ent)
            } else {
                extensionProfileAuthorized = false
            }
        } else {
            // 未嵌入扩展描述文件（例如未签名构建或外部分发签名阶段）不预先判死，由系统启动校验兜底
            extensionProfileAuthorized = true
        }
        if !canEnable && isEnabled && !isBusy {
            Task { await self.stop() }
        }
    }

    public func refreshStatus() {
        if usesUnifiedVPN {
            GnoixProxyVPNRegistry.shared.refreshVPNStatus()
            let nextEnabled = GnoixProxyVPNRegistry.shared.isEnabled
            if isEnabled != nextEnabled { isEnabled = nextEnabled }
            return
        }
        stateGeneration &+= 1
        let gen = stateGeneration
        Task { [weak self] in
            guard let self else { return }
            do {
                let managers = try await Self.loadAllManagers()
                guard gen == self.stateGeneration, !self.isBusy else { return }
                let matched = self.matchManager(in: managers)
                self.manager = matched
                self.apply(status: matched?.connection.status ?? .disconnected)
            } catch {
                guard gen == self.stateGeneration, !self.isBusy else { return }
                self.apply(status: .disconnected)
            }
        }
    }

    public func setEnabled(_ enabled: Bool) async {
        if enabled {
            await start()
        } else {
            await stop()
        }
    }

    public func start() async {
        if usesUnifiedVPN {
            await GnoixProxyVPNRegistry.shared.startLoopbackOnlyIfNeeded()
            return
        }
        refreshEligibility()
        guard canEnable else {
            lastError = disabledReason ?? "当前签名不满足内置回环开启条件"
            return
        }
        guard !isBusy else { return }
        stateGeneration &+= 1
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        // 若上一次断开尚未收尾，先最多等待 2s，避免 .disconnecting 期间再次拉起隧道
        if manager?.connection.status == .disconnecting {
            for _ in 0..<20 {
                guard manager?.connection.status == .disconnecting else { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if manager?.connection.status == .disconnecting {
                lastError = "内置回环 VPN 正在断开中，请稍后再试"
                return
            }
        }

        // iOS 同时仅允许一个活跃 Packet Tunnel，开启内置回环前先断开内置网络代理
        _ = await GnoixProxyVPNRegistry.shared.stopAndWaitUntilDisconnected()

        do {
            let managers = try await Self.loadAllManagers()
            let manager = matchManager(in: managers) ?? NETunnelProviderManager()
            if manager.connection.status == .disconnecting {
                for _ in 0..<20 {
                    guard manager.connection.status == .disconnecting else { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                if manager.connection.status == .disconnecting {
                    self.manager = manager
                    lastError = "内置回环 VPN 正在断开中，请稍后再试"
                    apply(status: manager.connection.status)
                    return
                }
            }
            let providerBundleID = Self.extensionBundleIdentifier
            let proto: NETunnelProviderProtocol
            if let existing = manager.protocolConfiguration as? NETunnelProviderProtocol {
                proto = existing
            } else {
                proto = NETunnelProviderProtocol()
            }
            proto.providerBundleIdentifier = providerBundleID
            proto.serverAddress = "10.7.0.1"
            proto.providerConfiguration = ["role": "loopback"]
            manager.protocolConfiguration = proto
            manager.localizedDescription = Self.providerDisplayName
            manager.isEnabled = true
            manager.isOnDemandEnabled = false

            try await Self.savePreferences(manager)
            try await Self.loadPreferences(manager)
            self.manager = manager
            try manager.connection.startVPNTunnel(options: [:])
            apply(status: manager.connection.status)
            NSLog("[BuiltInLoopback] 🚀 已请求启动内置回环 VPN (provider=%@)", providerBundleID)
        } catch {
            lastError = "开启内置回环失败：\(error.localizedDescription)"
            NSLog("[BuiltInLoopback] ⚠️ 开启失败: %@", error.localizedDescription)
            if let manager {
                apply(status: manager.connection.status)
            } else {
                apply(status: .disconnected)
            }
        }
    }

    public func stop() async {
        if usesUnifiedVPN {
            await GnoixProxyVPNRegistry.shared.stop()
            return
        }
        var waitTicks = 0
        while isBusy && waitTicks < 50 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            waitTicks += 1
        }
        guard !isBusy else {
            NSLog("[BuiltInLoopback] ⚠️ 前序操作仍未结束，暂缓停止请求")
            return
        }
        stateGeneration &+= 1
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        do {
            var target = manager
            if target == nil {
                let managers = try await Self.loadAllManagers()
                target = matchManager(in: managers)
            }
            guard let target else {
                apply(status: .disconnected)
                return
            }
            target.connection.stopVPNTunnel()
            target.isEnabled = false
            target.isOnDemandEnabled = false
            try? await Self.savePreferences(target)
            self.manager = target
            apply(status: target.connection.status)
            NSLog("[BuiltInLoopback] ⏹ 已请求停止内置回环 VPN")
        } catch {
            lastError = "关闭内置回环失败：\(error.localizedDescription)"
        }
    }

    /// 覆盖安装/更新宿主前先断开内置回环 VPN 并等待 `GnoixLoopbackTunnel.appex` 彻底退出，
    /// 避免系统因扩展被 `nesessionmanager` 占用而挂起安装任务。
    @discardableResult
    public func stopAndWaitUntilDisconnected(timeout: TimeInterval = 3.0) async -> Bool {
        if usesUnifiedVPN {
            return await GnoixProxyVPNRegistry.shared.stopAndWaitUntilDisconnected(timeout: timeout)
        }
        if manager == nil, let managers = try? await Self.loadAllManagers() {
            let matched = matchManager(in: managers)
            self.manager = matched
            if let status = matched?.connection.status {
                apply(status: status)
            }
        }

        let currentStatus = manager?.connection.status ?? .disconnected
        let shouldStop = isEnabled
            || currentStatus == .connected
            || currentStatus == .connecting
            || currentStatus == .reasserting
            || currentStatus == .disconnecting
        guard shouldStop else { return false }

        var busyWait = 0
        while isBusy && busyWait < 10 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            busyWait += 1
        }

        if currentStatus != .disconnecting {
            await stop()
        }

        let maxIterations = max(1, Int((timeout * 10).rounded(.up)))
        var disconnected = false
        for _ in 0..<maxIterations {
            let status = manager?.connection.status ?? .disconnected
            if status == .disconnected || status == .invalid {
                disconnected = true
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        let finalStatus = manager?.connection.status ?? .disconnected
        disconnected = disconnected || (finalStatus == .disconnected || finalStatus == .invalid)
        if disconnected {
            // 额外预留 250ms 给 nesessionmanager 释放 appex 进程与文件锁
            try? await Task.sleep(nanoseconds: 250_000_000)
            apply(status: finalStatus)
            LoopbackVPNManager.shared.refreshStatus()
            NSLog("[BuiltInLoopback] 🔌 覆盖安装前已断开内置回环 VPN (status=%ld)", Int(finalStatus.rawValue))
            return true
        } else {
            apply(status: finalStatus)
            LoopbackVPNManager.shared.refreshStatus()
            NSLog("[BuiltInLoopback] ⚠️ 等待内置回环 VPN 断开超时 (status=%ld)", Int(finalStatus.rawValue))
            return false
        }
    }

    // MARK: - 状态与管理器

    private func handleStatusDidChange() {
        guard let manager else {
            refreshStatus()
            return
        }
        apply(status: manager.connection.status)
        if manager.connection.status == .connected || manager.connection.status == .disconnected {
            LoopbackVPNManager.shared.refreshStatus()
        }
    }

    private func apply(status: NEVPNStatus) {
        let active: Bool
        switch status {
        case .connected, .connecting, .reasserting:
            active = true
        default:
            active = false
        }
        isEnabled = active
    }

    private func matchManager(in managers: [NETunnelProviderManager]) -> NETunnelProviderManager? {
        let bundleID = Self.extensionBundleIdentifier
        // 仅严格匹配 providerBundleIdentifier，禁止按显示名称模糊兜底，避免误改写同名他人 VPN 配置
        return managers.first { m in
            guard let proto = m.protocolConfiguration as? NETunnelProviderProtocol else {
                return false
            }
            return proto.providerBundleIdentifier == bundleID
        }
    }

    // MARK: - 权限检测

    static func entitlementsHaveVPNPermission(_ entitlements: [String: Any]) -> Bool {
        if let providers = entitlements["com.apple.developer.networking.networkextension"] as? [String] {
            let matched = providers.contains { raw in
                let lower = raw.lowercased()
                return lower == "packet-tunnel-provider" || lower == "packet-tunnel-provider-systemextension"
            }
            if matched { return true }
        }
        return false
    }

    private static func profileEntitlements(at url: URL?) -> [String: Any]? {
        guard let url,
              FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let plistData = SigningEngine.shared.extractPlistFromMobileProvision(data),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else {
            return nil
        }
        return entitlements
    }

    public static func hostProfileHasVPNEntitlement() -> Bool {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Optional(Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision"))
        ]
        for case let url? in candidates {
            if let ent = profileEntitlements(at: url) {
                return entitlementsHaveVPNPermission(ent)
            }
        }
        return false
    }

    private static var loopbackExtensionURL: URL? {
        guard let pluginsURL = Bundle.main.builtInPlugInsURL else { return nil }
        let url = pluginsURL.appendingPathComponent(extensionBundleName, isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private static var loopbackExtensionProfileURL: URL? {
        loopbackExtensionURL?.appendingPathComponent("embedded.mobileprovision")
    }

    private static var extensionBundleIdentifier: String {
        if let extURL = loopbackExtensionURL,
           let data = try? Data(contentsOf: extURL.appendingPathComponent("Info.plist")),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let bundleID = plist["CFBundleIdentifier"] as? String,
           !bundleID.isEmpty {
            return bundleID
        }
        return (Bundle.main.bundleIdentifier ?? "cn.oily.gnoix") + ".loopback"
    }

    // MARK: - NetworkExtension 异步封装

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
