//
//  ModuleRegistry.swift
//  ModuleKit
//
//  模块注册与按需实例化。
//  装配层通过注册表拿到模块列表，**不再 import 任何具体模块类型**。
//

import Foundation
import SwiftUI

/// 已就绪（可参与 Tab 装配）的模块记录
public struct RegisteredModule: Identifiable {
    public var id: String { descriptor.id }
    public let descriptor: GnoixModuleDescriptor
    public let capabilities: Set<GnoixCapability>
    /// 懒实例化：只有真正需要视图时才构造模块对象
    public let makeModule: () -> GnoixModule
    /// 实例创建后的登记回调：用于注册模块自带 surface / environment / 引擎等。
    /// 实例被释放后这些登记会一并清理，重新启用时再按新实例登记。
    public let onInstanceCreated: ((GnoixModule) -> Void)?

    /// 保留 3 参数构造器以维持 GnoixPluginKit 二进制 ABI 兼容，确保既有 .gnoixplugin 可直接 dlopen。
    public init(
        descriptor: GnoixModuleDescriptor,
        capabilities: Set<GnoixCapability>,
        makeModule: @escaping () -> GnoixModule
    ) {
        self.init(
            descriptor: descriptor,
            capabilities: capabilities,
            makeModule: makeModule,
            onInstanceCreated: nil
        )
    }

    public init(
        descriptor: GnoixModuleDescriptor,
        capabilities: Set<GnoixCapability>,
        makeModule: @escaping () -> GnoixModule,
        onInstanceCreated: ((GnoixModule) -> Void)?
    ) {
        self.descriptor = descriptor
        self.capabilities = capabilities
        self.makeModule = makeModule
        self.onInstanceCreated = onInstanceCreated
    }
}

/// 模块注册表。
///
/// 使用方式（装配层）：
/// ```swift
/// ModuleRegistry.shared.register(Self.makeVideoRegistration())
/// ...
/// ForEach(ModuleRegistry.shared.sortedModules) { module in ... }
/// ```
@MainActor
public final class ModuleRegistry {
    public static let shared = ModuleRegistry()

    private var registrations: [String: RegisteredModule] = [:]
    private var instances: [String: GnoixModule] = [:]

    /// 已被禁用/加载失败的模块 id（用于降级：装配层跳过并给出提示）
    private var disabledModuleIDs: Set<String> = []

    /// 正在播放能力（音乐模块提供，外壳只读协议，不认识具体类型）
    public weak var nowPlaying: GnoixNowPlayingProviding?

    /// 模块自有弹层提供者（按 moduleID 索引，外壳只挂载不持有状态）
    private var surfaceProviders: [String: GnoixModuleSurfaceProviding] = [:]

    public func registerSurface(_ provider: GnoixModuleSurfaceProviding, for id: String) {
        surfaceProviders[id] = provider
    }

    /// 模块提供、需注入 SwiftUI 环境的对象
    private var environmentProviders: [String: GnoixModuleEnvironmentProviding] = [:]

    public func registerEnvironment(_ provider: GnoixModuleEnvironmentProviding, for id: String) {
        environmentProviders[id] = provider
    }

    /// 汇总所有模块的环境对象（id 稳定排序，保证注入顺序一致）
    public func aggregatedEnvironmentObjects() -> [(id: String, object: any ObservableObject)] {
        environmentProviders.keys.sorted().flatMap { key in
            environmentProviders[key]?.environmentObjects() ?? []
        }
    }

    public func surface(for id: String) -> GnoixModuleSurfaceProviding? {
        surfaceProviders[id]
    }

    public var allSurfaceProviders: [GnoixModuleSurfaceProviding] {
        Array(surfaceProviders.values)
    }

    private init() {}

    // MARK: - 注册

    /// 是否已注册（插件加载后，内置注册器用它让位）
    public func contains(id: String) -> Bool {
        registrations[id] != nil
    }

    public func register(_ module: RegisteredModule) {
        registrations[module.id] = module
        // 同步到非隔离目录，供 AppLaunchPage 等纯值上下文查询
        ModuleDescriptorCatalog.shared.update(module.descriptor)
    }

    public func register(contentsOf modules: [RegisteredModule]) {
        modules.forEach(register)
    }

    public func unregister(id: String) {
        releaseInstance(for: id)
        registrations.removeValue(forKey: id)
        disabledModuleIDs.remove(id)
        ModuleDescriptorCatalog.shared.remove(id: id)
    }

    /// 禁用模块（能力不足、加载失败、用户关闭）
    public func disable(id: String, reason: String? = nil) {
        // 先走完整卸载生命周期，再移除实例与模块自带登记。
        // 顺序不能反过来：旧实现先 remove 实例，导致 moduleWillUnload 永远不会执行。
        releaseInstance(for: id)
        disabledModuleIDs.insert(id)
    }

    public func enable(id: String) {
        disabledModuleIDs.remove(id)
    }

    public func isDisabled(id: String) -> Bool {
        disabledModuleIDs.contains(id)
    }

    // MARK: - 查询

    /// 按 order 排序后的可用模块（已剔除禁用项）
    public var sortedModules: [RegisteredModule] {
        registrations.values
            .filter { !disabledModuleIDs.contains($0.descriptor.id) }
            .sorted { lhs, rhs in
                if lhs.descriptor.order == rhs.descriptor.order {
                    return lhs.descriptor.id < rhs.descriptor.id
                }
                return lhs.descriptor.order < rhs.descriptor.order
            }
    }

    public func module(id: String) -> RegisteredModule? {
        registrations[id]
    }

    // MARK: - 实例化（懒加载）

    /// 取模块实例；首次调用时构造并缓存。
    public func instance(for id: String) -> GnoixModule? {
        if let existing = instances[id] {
            return existing
        }
        guard let registration = registrations[id] else { return nil }
        let module = registration.makeModule()
        instances[id] = module
        registration.onInstanceCreated?(module)
        return module
    }

    /// 释放模块实例（模块被卸载 / 内存告警）
    public func releaseInstance(for id: String) {
        if let module = instances.removeValue(forKey: id) {
            module.moduleWillUnload()
        }
        surfaceProviders.removeValue(forKey: id)
        environmentProviders.removeValue(forKey: id)
    }

    public func releaseAllInstances() {
        let loaded = Array(instances.values)
        instances.removeAll()
        loaded.forEach { $0.moduleWillUnload() }
        surfaceProviders.removeAll()
        environmentProviders.removeAll()
    }

    /// 仅当当前正在播放提供者就是该实例时清空，避免旧实例误清新实例。
    public func clearNowPlaying(if provider: GnoixNowPlayingProviding) {
        guard let current = nowPlaying, current === provider else { return }
        nowPlaying = nil
    }

    // MARK: - 生命周期派发

    public func notifyActivated(id: String) {
        instance(for: id)?.moduleDidActivate()
    }

    public func notifyDeactivated(id: String) {
        instances[id]?.moduleDidDeactivate()
    }
}
