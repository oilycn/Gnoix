//
//  ShellModuleRouter.swift
//  ModuleKit / Shell
//
//  路由单例：启动早期由 SceneDelegate 完成模块注册，
//  随后 ContentView 在 onAppear 里把真实 UI 动作绑定上来。
//

import Foundation
import GnoixPluginKit

@MainActor
public final class ShellModuleRouter: GnoixHostRouting {
    public static let shared = ShellModuleRouter()

    /// 由外壳视图绑定：打开当前内容的搜索
    public var onSearch: (() -> Void)?
    /// 由外壳视图绑定：打开当前内容的历史
    public var onHistory: (() -> Void)?

    private init() {}

    public func requestSearch() { onSearch?() }
    public func requestHistory() { onHistory?() }
    public func contentDidLoad(moduleID: String) {}
}
