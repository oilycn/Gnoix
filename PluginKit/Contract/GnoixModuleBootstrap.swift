//
//  GnoixModuleBootstrap.swift
//  ModuleKit
//
//  模块自注册协议。
//  ModuleKit 不认识任何具体模块：每个模块提供自己的注册器，
//  外壳只持有一份"注册器清单"，因此新增模块无需改动 ModuleKit 与外壳逻辑。
//

import SwiftUI

/// 模块标题集中管理，便于后续统一接入 .localized
public enum GnoixModuleTitles {
    public static let video = "视频"
    public static let novel = "小说"
    public static let music = "音乐"
}

/// 模块自注册器：每个可插拔模块实现它，负责把自己登记到注册表。
@MainActor
public protocol GnoixModuleRegistrar {
    /// 注册顺序（小的先注册）
    static var registrationOrder: Int { get }
    /// 执行注册
    static func register(routing: GnoixHostRouting)
}

@MainActor
public enum GnoixModuleBootstrap {
    private static var didBootstrap = false

    /// 由外壳在启动时填入内置模块的注册器清单（这是外壳唯一"知道"模块的地方）
    public static var registrars: [any GnoixModuleRegistrar.Type] = []

    /// 执行注册。按 registrationOrder 排序，保证顺序稳定。
    public static func registerBuiltInModules(routing: GnoixHostRouting) {
        guard !didBootstrap else { return }
        didBootstrap = true

        for registrar in registrars.sorted(by: { $0.registrationOrder < $1.registrationOrder }) {
            registrar.register(routing: routing)
        }
    }

    /// 为主 App 之外的使用场景（预览、单测）重置
    public static func resetForTesting() {
        didBootstrap = false
        ModuleRegistry.shared.releaseAllInstances()
    }
}
