//
//  ModuleDescriptorCatalog.swift
//  ModuleKit
//
//  给非 MainActor 的上下文（如 AppLaunchPage.displayName）提供模块描述符查询。
//  ModuleRegistry 在注册时同步刷新这里。
//

import Foundation

public final class ModuleDescriptorCatalog: @unchecked Sendable {
    public static let shared = ModuleDescriptorCatalog()

    private var descriptors: [String: GnoixModuleDescriptor] = [:]
    private let lock = NSLock()

    private init() {}

    public func update(_ descriptor: GnoixModuleDescriptor) {
        lock.lock(); defer { lock.unlock() }
        descriptors[descriptor.id] = descriptor
    }

    public func remove(id: String) {
        lock.lock(); defer { lock.unlock() }
        descriptors.removeValue(forKey: id)
    }

    public func descriptor(for id: String) -> GnoixModuleDescriptor? {
        lock.lock(); defer { lock.unlock() }
        return descriptors[id]
    }

    public var allDescriptors: [GnoixModuleDescriptor] {
        lock.lock(); defer { lock.unlock() }
        return descriptors.values.sorted { $0.order < $1.order }
    }
}
