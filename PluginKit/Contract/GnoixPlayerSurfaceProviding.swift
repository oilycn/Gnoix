//
//  GnoixPlayerSurfaceProviding.swift
//  PluginKit / Contract
//
//  宿主向插件提供"网页播放器"这类通用界面能力，
//  插件无需引用宿主的具体 View 类型。
//

import SwiftUI

@MainActor
public protocol GnoixPlayerSurfaceProviding: AnyObject {
    /// 按 URL 提供一个网页播放视图
    func makeWebPlayer(url: String) -> AnyView
}

@MainActor
public final class GnoixPlayerSurfaceRegistry {
    public static weak var provider: GnoixPlayerSurfaceProviding?

    public static func makeWebPlayer(url: String) -> AnyView {
        provider?.makeWebPlayer(url: url)
            ?? AnyView(Color.black)
    }
}
