//
//  BuiltinModules.swift
//  Gnoix (外壳)
//
//  外壳唯一"认识"内置模块的地方：给出注册器清单。
//  新增模块时只需在此追加一行，ModuleKit 与其余外壳代码无需改动。
//

import Foundation
import GnoixPluginKit

@MainActor
enum BuiltinModules {
    /// 外壳在这里登记内置模块。红果为内置业务模块；
    /// 视频 / 小说 / 音乐 / 定位仍以运行时插件提供。
    /// 新增模块只需在此追加一行，ModuleKit 与其余外壳代码无需改动。
    static let registrars: [any GnoixModuleRegistrar.Type] = []
}
