//
//  ModuleSelfCheck.swift
//  ModuleKit
//
//  模块自检：在真机/模拟器上验证装配是否完整。
//  这是"功能不回退"的可观测证据——出问题时系统日志里直接能看到缺什么。
//

import Foundation
import GnoixPluginKit

@MainActor
public enum ModuleSelfCheck {
    public struct Result {
        public var passed: [String] = []
        public var failed: [String] = []
        public var warnings: [String] = []

        public var isHealthy: Bool { failed.isEmpty }

        public func summary() -> String {
            var lines = ["模块自检：\(passed.count) 通过 / \(failed.count) 失败 / \(warnings.count) 提示"]
            lines += passed.map { "  ✅ \($0)" }
            lines += failed.map { "  ❌ \($0)" }
            lines += warnings.map { "  ⚠️ \($0)" }
            return lines.joined(separator: "\n")
        }
    }

    /// 执行自检并把结果写入系统日志
    @discardableResult
    public static func run(expecting expectedModuleIDs: [String] = []) -> Result {
        var result = Result()
        let modules = ModuleRegistry.shared.sortedModules

        // 1. 注册表非空
        if modules.isEmpty {
            result.failed.append("注册表为空，没有任何模块被注册")
        } else {
            result.passed.append("已注册 \(modules.count) 个模块：" + modules.map(\.id).joined(separator: ", "))
        }

        // 2. 期望的模块都在
        for id in expectedModuleIDs {
            if modules.contains(where: { $0.id == id }) {
                result.passed.append("模块 \(id) 已注册")
            } else {
                result.failed.append("模块 \(id) 未注册")
            }
        }

        // 3. 每个注册模块都能实例化
        for module in modules {
            if ModuleRegistry.shared.instance(for: module.id) == nil {
                result.failed.append("模块 \(module.id) 无法实例化")
            }
        }

        // 4. 描述符目录同步（Tab 名称/图标依赖它）
        for module in modules {
            if ModuleDescriptorCatalog.shared.descriptor(for: module.id) == nil {
                result.failed.append("模块 \(module.id) 描述符未同步到目录")
            }
            let page = AppLaunchPage(rawValue: module.id)
            if page == nil {
                result.failed.append("模块 \(module.id) 无法解析为 Tab 页")
            }
        }

        // 5. 弹层提供者
        let surfaces = ModuleRegistry.shared.allSurfaceProviders.count
        if surfaces == 0 {
            result.warnings.append("没有任何模块提供弹层（搜索/历史等将由外壳承担）")
        } else {
            result.passed.append("\(surfaces) 个模块提供了自有弹层")
        }

        // 6. 环境注入
        let envCount = ModuleRegistry.shared.aggregatedEnvironmentObjects().count
        if envCount == 0 {
            result.warnings.append("没有模块提供环境对象")
        } else {
            result.passed.append("已注入 \(envCount) 个模块环境对象")
        }

        // 7. 插件状态
        let pluginDir = ModulePluginLoader.shared.pluginsDirectory
        let discovered = ModulePluginLoader.shared.discover()
        if discovered.isEmpty {
            result.passed.append("未安装运行时插件（目录：Plugins）")
        } else {
            let names = discovered.map { $0.manifest.id }.joined(separator: ", ")
            result.passed.append("发现 \(discovered.count) 个插件：\(names)")
        }
        _ = pluginDir


        SystemLogManager.shared.log(result.summary(), level: result.isHealthy ? .info : .error, tag: "ModuleKit")
        return result
    }
}
