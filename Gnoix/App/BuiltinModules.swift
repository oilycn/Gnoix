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
    /// 外壳在这里登记内置模块。
    /// 红果 / 视频 / 小说 / 音乐 / 定位现在都以运行时插件提供，宿主本身不内置任何业务模块。
    /// 新增内置模块只需在此追加一行，ModuleKit 与其余外壳代码无需改动。
    static let registrars: [any GnoixModuleRegistrar.Type] = []
}
