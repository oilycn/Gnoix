//
//  GnoixDeveloperServicesBridge.swift
//  PluginKit / Contract
//
//  宿主 ↔ 插件开发者服务桥接契约：
//  插件（例如定位插件 DVT 底层）通过该注册表请求宿主确保开发者磁盘镜像 (DDI) 已挂载。
//

import Foundation

@MainActor
public protocol GnoixDeveloperServicesProviding: AnyObject {
    /// 宿主当前 DDI 状态描述，仅用于日志/诊断展示。
    var developerDiskImageStatusText: String { get }

    /// 确保当前设备开发者磁盘镜像 (DDI) 已挂载；未挂载时由宿主自动下载并挂载。
    func ensureDeveloperDiskImageMounted() async throws
}

@MainActor
public final class GnoixDeveloperServicesRegistry {
    public static let shared = GnoixDeveloperServicesRegistry()

    /// 宿主启动时注入实现，插件通过注册表调用，无需直接链接宿主业务框架。
    public weak var provider: GnoixDeveloperServicesProviding?

    private init() {}

    public var isAvailable: Bool { provider != nil }

    public var developerDiskImageStatusText: String {
        provider?.developerDiskImageStatusText ?? "未连接宿主开发者服务"
    }

    public func ensureDeveloperDiskImageMounted() async throws {
        guard let provider else {
            throw NSError(
                domain: "GnoixPluginKit.DeveloperServices",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "当前宿主未注册开发者服务桥接，无法自动挂载开发者镜像 (DDI)，请更新 Gnoix 宿主"]
            )
        }
        try await provider.ensureDeveloperDiskImageMounted()
    }
}
