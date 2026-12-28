//
//  GnoixMCPBridge.swift
//  PluginKit / Contract
//
//  宿主 ↔ MCPPlugin 解耦桥接契约：
//  - 宿主仅保留轻量容器工具桥接协议与动态弹窗占位；
//  - MCPPlugin 动态插件提供本地 HTTP/SSE/JSON-RPC 2.0 调试服务、令牌管理、审计日志与控制面板 UI。
//

import Foundation
import Combine
import SwiftUI

// MARK: - 宿主容器能力桥接协议

@MainActor
public protocol GnoixMCPHostBridging: AnyObject {
    /// 设备当前局域网 IPv4 地址（优先 en0）
    var primaryLANIPv4: String? { get }

    /// 供 GET /status 汇总的容器实时指标
    func statusMetrics() -> (installedAppsCount: Int, sharedTweaksCount: Int, isJITEnabled: Bool)

    /// 导入插件已校验并落盘的临时 Tweak 文件到指定沙盒应用或公共库
    func importTweakFile(at tempURL: URL, appId: String?, isShared: Bool) async throws -> String

    /// 执行其余容器侧调试工具（list_sandbox_apps、get_app_info、list_tweaks 等）
    func executeContainerTool(name: String, arguments: [String: Any]) async throws -> String
}

// MARK: - MCP 运行时提供者契约

@MainActor
public protocol GnoixMCPProviding: AnyObject {
    var isRunning: Bool { get }
    var port: UInt16 { get }
    var stateChangedPublisher: AnyPublisher<Void, Never> { get }

    func start()
    func stop()
    func makeControlView() -> AnyView
}

// MARK: - 宿主全局 MCP 注册表

@MainActor
public final class GnoixMCPRegistry: ObservableObject {
    public static let shared = GnoixMCPRegistry()

    public static let pluginID = "mcp"
    public static let mcpEnabledKey = "Gnoix_MCP_Server_Enabled"

    @Published public private(set) var isPluginLoaded: Bool = false
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var port: UInt16 = 8765

    public weak var hostBridge: GnoixMCPHostBridging?

    private var pluginProvider: GnoixMCPProviding?
    private var stateCancellable: AnyCancellable?

    private init() {}

    public func registerPlugin(_ provider: GnoixMCPProviding) {
        pluginProvider = provider
        isPluginLoaded = true
        syncState(from: provider)
        stateCancellable = provider.stateChangedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak provider] _ in
                guard let self, let provider, self.pluginProvider === provider else { return }
                self.syncState(from: provider)
            }
    }

    public func unregisterPlugin() {
        stateCancellable = nil
        pluginProvider = nil
        isPluginLoaded = false
        isRunning = false
        port = 8765
    }

    private func syncState(from provider: GnoixMCPProviding) {
        if isRunning != provider.isRunning { isRunning = provider.isRunning }
        if port != provider.port { port = provider.port }
    }

    public func start() {
        pluginProvider?.start()
    }

    public func stop() {
        pluginProvider?.stop()
    }

    public func makeControlView() -> AnyView? {
        pluginProvider?.makeControlView()
    }
}
