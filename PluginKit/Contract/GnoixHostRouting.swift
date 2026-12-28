//
//  GnoixHostRouting.swift
//  ModuleKit
//
//  方向：模块 → 外壳的 UI 请求。
//  模块不直接操作外壳的导航状态，只发出"我想搜索/我想看历史"这类意图。
//

import SwiftUI
import Combine

@MainActor
public protocol GnoixHostRouting: AnyObject {
    /// 请求宿主打开搜索
    func requestSearch()

    /// 请求宿主打开历史记录
    func requestHistory()

    /// 模块内容加载完成（宿主可据此做懒加载收尾、埋点等）
    func contentDidLoad(moduleID: String)

    /// 请求宿主打开全局设置（模块不得直接构造设置页）
    func requestSettings()
}

// MARK: - 正在播放（音乐模块 → 外壳的小/全屏播放器承载）

/// 外壳需要一个稳定的"当前播放"抽象来渲染迷你播放器，
/// 而不应该知道 MusicPlayerManager 的存在。
@MainActor
public protocol GnoixNowPlayingProviding: AnyObject {
    /// 是否有正在播放/暂停中的曲目
    var hasTrack: Bool { get }
    /// 曲目变化通知（外壳用来驱动动画与布局）
    var trackChangedPublisher: AnyPublisher<Bool, Never> { get }
    /// 迷你播放器视图
    func makeMiniPlayerView() -> AnyView
    /// 全屏播放器承载视图（内部自行处理全屏呈现）
    func makeFullPlayerPresenter() -> AnyView
}

public extension GnoixNowPlayingProviding {
    /// 提供该正在播放能力的模块 ID（供宿主跳回对应 Tab）
    var ownerModuleID: String { GnoixBuiltinModuleID.music }

    /// 宿主更新前按需暂停播放（避免宿主强转具体插件协议）
    func pauseForHostUpdateIfNeeded() {
        if let widgetProvider = self as? GnoixMusicWidgetProviding,
           let state = widgetProvider.widgetMusicState,
           state.isPlaying {
            widgetProvider.widgetTogglePlayPause()
        }
    }
}

public extension GnoixHostRouting {
    func requestSettings() {}
}

// MARK: - 内置模块标识（外壳与模块共享的字符串常量，避免外壳 import 模块类型）

public enum GnoixBuiltinModuleID {
    /// 历史视频插件 ID（仅用于兼容旧配置）
    public static let video = "video"
    public static let yingmu = "yingmu"
    public static let novel = "novel"
    public static let music = "music"
}

// MARK: - 模块自有弹层（搜索 / 历史 / 详情等二级界面）

/// 模块可以自带"弹层界面"，由宿主统一挂载一次。
/// 这样导航状态归属模块，外壳不再持有任何模块领域的 UI 状态。
@MainActor
public protocol GnoixModuleSurfaceProviding: AnyObject {
    /// 宿主在主界面挂载此视图（透明、零尺寸、内部负责 present）
    func makeOverlayPresenter() -> AnyView

    /// 打开模块搜索
    func openSearch()

    /// 打开模块历史
    func openHistory()
}

// MARK: - 模块向宿主提供的环境依赖

/// 模块可以把自己需要的全局对象（如影视源管理器）交给宿主注入 SwiftUI 环境，
/// 这样 `SceneDelegate` 不必 import 任何模块类型。
@MainActor
public protocol GnoixModuleEnvironmentProviding: AnyObject {
    /// 需要注入进 SwiftUI 环境的对象（按稳定 id 排序后注入）
    func environmentObjects() -> [(id: String, object: any ObservableObject)]
}

// MARK: - 路由访问点

/// 宿主在启动时把真实路由注入这里，插件通过它请求宿主能力，
/// 无需引用宿主的 `ShellModuleRouter` 实现。
@MainActor
public enum GnoixRouterAccess {
    public static weak var router: GnoixHostRouting?

    public static func requestSettings() { router?.requestSettings() }
    public static func requestSearch() { router?.requestSearch() }
    public static func requestHistory() { router?.requestHistory() }
}
