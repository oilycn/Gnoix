//
//  GnoixModule.swift
//  ModuleKit
//
//  模块契约：Core 只认这个协议，不认识任何具体模块类型。
//  依赖方向必须是 模块 → Core（单向），Core 永远不 import 具体模块。
//

import SwiftUI

// MARK: - 模块元信息

/// 模块的静态描述信息，供装配层（Tab 生成）与设置页使用。
public struct GnoixModuleDescriptor: Identifiable, Equatable {
    /// 稳定标识，用于持久化（选中 Tab、模块开关、数据目录命名）。**一经发布不可更改。**
    public let id: String
    /// 显示名（已本地化）
    public let title: String
    /// SF Symbol 名称
    public let iconSystemName: String
    /// Tab 排序，数值小的靠前
    public let order: Int
    /// 模块版本，用于模块市场与兼容性判断
    public let version: String

    public init(
        id: String,
        title: String,
        iconSystemName: String,
        order: Int,
        version: String = "1.0.0"
    ) {
        self.id = id
        self.title = title
        self.iconSystemName = iconSystemName
        self.order = order
        self.version = version
    }
}

// MARK: - 能力声明

/// 模块向宿主声明自己需要的能力，由宿主决定是否可用、是否降级。
/// 模块**不允许**直接访问 AutoSign / Container，只能通过能力间接获得。
public enum GnoixCapability: String, Hashable, CaseIterable {
    /// 需要 JIT 才能完整工作（如模拟器、部分游戏）
    case jit
    /// 需要后台音频播放（音乐模块）
    case backgroundAudio
    /// 需要本地网络访问（投屏、局域网源）
    case localNetwork
    /// 需要写入较大的缓存（视频下载）
    case largeCache
}

// MARK: - 模块入口协议

/// 一个可插拔的业务模块。
///
/// 实现要点：
/// 1. 只依赖 `GnoixModuleContext` 注入的服务，**禁止**直接使用全局单例；
/// 2. **禁止** import 其它模块；
/// 3. 视图构建方法在主线程调用，可以安全地持有 SwiftUI 状态。
@MainActor
public protocol GnoixModule: AnyObject {
    /// 静态描述信息
    static var descriptor: GnoixModuleDescriptor { get }

    /// 该模块需要宿主提供的能力
    static var capabilities: Set<GnoixCapability> { get }

    /// 创建模块根视图（作为 Tab 内容）
    func makeRootView(context: GnoixModuleContext) -> AnyView

    /// 创建模块设置页；返回 nil 表示该模块没有独立设置
    func makeSettingsView(context: GnoixModuleContext) -> AnyView?

    /// 模块被激活（用户切到该 Tab）。用于延迟加载、恢复播放等。
    func moduleDidActivate()

    /// 模块被挂起（用户切走或 App 进入后台）。用于暂停轮询、释放资源。
    func moduleDidDeactivate()

    /// 宿主即将清理模块实例（可选：保存草稿、停止播放）
    func moduleWillUnload()
}

// 默认实现：让简单模块不必实现全部回调
public extension GnoixModule {
    static var capabilities: Set<GnoixCapability> { [] }
    func makeSettingsView(context: GnoixModuleContext) -> AnyView? { nil }
    func moduleDidActivate() {}
    func moduleDidDeactivate() {}
    func moduleWillUnload() {}
}

// MARK: - 模块工厂

/// 用于注册表按需实例化模块，避免 App 启动时就构造所有模块对象。
public protocol GnoixModuleFactory {
    static var descriptor: GnoixModuleDescriptor { get }
    static func makeModule() -> GnoixModule
}
