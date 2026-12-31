//
//  GnoixProxyVPNBridge.swift
//  PluginKit / Contract
//
//  宿主 ↔ ProxyVPNPlugin 解耦桥接契约：
//  - 宿主保留极薄的纯回环兜底控制器与 GnoixProxyTunnel.appex 扩展管理；
//  - ProxyVPNPlugin 动态插件提供 Clash/SingBox 解析、订阅、测速、分流规则与完整代理 UI。
//

import Foundation
import Combine
import SwiftUI
import NetworkExtension

// MARK: - 扩展组件下载/导入/重签桥接

@MainActor
public protocol GnoixProxyVPNExtensionBridging: AnyObject {
    var isWorking: Bool { get }
    var statusMessage: String? { get }
    var lastError: String? { get }
    var installedExtensionVersionText: String? { get }
    func clearFeedback()
    func downloadAndInstall() async -> (success: Bool, message: String)
    func importPackage(from sourceURL: URL) async -> (success: Bool, message: String)
}

@MainActor
public final class GnoixProxyVPNExtensionState: ObservableObject {
    public static let shared = GnoixProxyVPNExtensionState()

    @Published public var isWorking: Bool = false
    @Published public var statusMessage: String? = nil
    @Published public var lastError: String? = nil
    @Published public var installedExtensionVersionText: String? = nil

    public weak var bridge: GnoixProxyVPNExtensionBridging? {
        didSet {
            syncFromBridge()
        }
    }

    private init() {}

    public func syncFromBridge() {
        guard let bridge else { return }
        if isWorking != bridge.isWorking { isWorking = bridge.isWorking }
        if statusMessage != bridge.statusMessage { statusMessage = bridge.statusMessage }
        if lastError != bridge.lastError { lastError = bridge.lastError }
        if installedExtensionVersionText != bridge.installedExtensionVersionText {
            installedExtensionVersionText = bridge.installedExtensionVersionText
        }
    }

    public func clearFeedback() {
        bridge?.clearFeedback()
        syncFromBridge()
    }

    public func downloadAndInstall() async -> (success: Bool, message: String) {
        guard let bridge else {
            return (false, "宿主扩展管理桥接尚未就绪")
        }
        let result = await bridge.downloadAndInstall()
        syncFromBridge()
        return result
    }

    public func importPackage(from sourceURL: URL) async -> (success: Bool, message: String) {
        guard let bridge else {
            return (false, "宿主扩展管理桥接尚未就绪")
        }
        let result = await bridge.importPackage(from: sourceURL)
        syncFromBridge()
        return result
    }
}

// MARK: - 代理 VPN 运行时提供者契约

@MainActor
public protocol GnoixProxyVPNProviding: AnyObject {
    var isEnabled: Bool { get }
    var isBusy: Bool { get }
    var lastError: String? { get }
    var connectionStatus: NEVPNStatus { get }
    var isLoopbackMode: Bool { get }
    var statusDisplayText: String { get }
    var stateChangedPublisher: AnyPublisher<Void, Never> { get }

    func startLoopbackOnlyIfNeeded() async
    func stop() async
    func stopAndWaitUntilDisconnected(timeout: TimeInterval) async -> Bool
    func refreshVPNStatus()
    func makeHomeView(showsCloseButton: Bool) -> AnyView?
}

// MARK: - 宿主全局代理 VPN 注册表（插件优先，未安装时退回宿主纯回环兜底）

@MainActor
public final class GnoixProxyVPNRegistry: ObservableObject {
    public static let shared = GnoixProxyVPNRegistry()
    public static let pluginID = "proxyvpn"

    @Published public private(set) var isPluginLoaded: Bool = false
    @Published public private(set) var isEnabled: Bool = false
    @Published public private(set) var isBusy: Bool = false
    @Published public private(set) var lastError: String? = nil
    @Published public private(set) var connectionStatus: NEVPNStatus = .disconnected
    @Published public private(set) var isLoopbackMode: Bool = false
    @Published public private(set) var statusDisplayText: String = "未连接"

    /// 供插件在 VPN 状态变动时回调宿主刷新回环通道盾牌状态
    public var onRefreshHostLoopbackStatus: (() -> Void)?

    /// 加密仓库桥接（由宿主绑定至 GnoixVault，确保拆成插件后继续读写原加密记录、零数据丢失）
    public var onReadVault: ((String) -> Data?)?
    public var onStoreVault: ((String, Data) throws -> Void)?

    private var fallbackProvider: GnoixProxyVPNProviding?
    private var pluginProvider: GnoixProxyVPNProviding?
    private var stateCancellable: AnyCancellable?

    private var activeProvider: GnoixProxyVPNProviding? {
        pluginProvider ?? fallbackProvider
    }

    private init() {}

    public func registerFallback(_ provider: GnoixProxyVPNProviding) {
        fallbackProvider = provider
        if pluginProvider == nil {
            rebindActiveProvider()
        }
    }

    public func registerPlugin(_ provider: GnoixProxyVPNProviding) {
        pluginProvider = provider
        isPluginLoaded = true
        rebindActiveProvider()
    }

    public func unregisterPlugin() {
        pluginProvider = nil
        isPluginLoaded = false
        rebindActiveProvider()
    }

    private func rebindActiveProvider() {
        stateCancellable = nil
        guard let provider = activeProvider else {
            isEnabled = false
            isBusy = false
            lastError = nil
            connectionStatus = .disconnected
            isLoopbackMode = false
            statusDisplayText = "未连接"
            return
        }
        syncState(from: provider)
        stateCancellable = provider.stateChangedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak provider] _ in
                guard let self, let provider, self.activeProvider === provider else { return }
                self.syncState(from: provider)
            }
    }

    private func syncState(from provider: GnoixProxyVPNProviding) {
        if isEnabled != provider.isEnabled { isEnabled = provider.isEnabled }
        if isBusy != provider.isBusy { isBusy = provider.isBusy }
        if lastError != provider.lastError { lastError = provider.lastError }
        if connectionStatus != provider.connectionStatus { connectionStatus = provider.connectionStatus }
        if isLoopbackMode != provider.isLoopbackMode { isLoopbackMode = provider.isLoopbackMode }
        if statusDisplayText != provider.statusDisplayText { statusDisplayText = provider.statusDisplayText }
    }

    public func startLoopbackOnlyIfNeeded() async {
        await activeProvider?.startLoopbackOnlyIfNeeded()
    }

    public func stop() async {
        await activeProvider?.stop()
    }

    @discardableResult
    public func stopAndWaitUntilDisconnected(timeout: TimeInterval = 3.0) async -> Bool {
        guard let activeProvider else { return false }
        return await activeProvider.stopAndWaitUntilDisconnected(timeout: timeout)
    }

    public func refreshVPNStatus() {
        activeProvider?.refreshVPNStatus()
    }

    public func makeHomeView(showsCloseButton: Bool) -> AnyView? {
        pluginProvider?.makeHomeView(showsCloseButton: showsCloseButton)
    }
}
