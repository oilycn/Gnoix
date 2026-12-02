//
//  GnoixPluginEntryPoint.swift
//  PluginKit
//
//  插件入口契约。
//
//  为什么用 @objc 而不是纯 Swift 符号：
//  Swift 没有稳定 ABI，跨动态库按符号查找极易因版本差异失败；
//  Objective-C 运行时的类名查找是稳定的，项目里已有的 CustomSwitcher 加载也用的这套。
//

import Foundation

/// 插件入口：插件导出一个 `@objc(类名)` 的 NSObject 子类实现本协议。
/// 宿主通过 `NSClassFromString(manifest.entryClass)` 找到它并调用 `register()`。
@objc(GnoixPluginEntryPoint)
@MainActor
public protocol GnoixPluginEntryPoint: AnyObject {
    /// 注册本插件的模块（必须已由宿主完成 PluginKit 加载）
    static func register()
}

/// 加载结果
public enum GnoixPluginLoadOutcome: Equatable {
    case loaded(moduleID: String, name: String)
    case skipped(String)
    case failed(String)

    public var isLoaded: Bool {
        if case .loaded = self { return true }
        return false
    }

    public var description: String {
        switch self {
        case .loaded(let id, let name): return "✅ 已加载插件 \(name)（\(id)）"
        case .skipped(let reason): return "⏭ 跳过插件：\(reason)"
        case .failed(let error): return "❌ 插件加载失败：\(error)"
        }
    }
}
