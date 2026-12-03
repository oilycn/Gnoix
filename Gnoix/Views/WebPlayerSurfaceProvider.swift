//
//  WebPlayerSurfaceProvider.swift
//  宿主实现：把网页播放器能力提供给插件
//

import SwiftUI
import GnoixPluginKit

@MainActor
final class WebPlayerSurfaceProvider: GnoixPlayerSurfaceProviding {
    static let shared = WebPlayerSurfaceProvider()
    private init() {}

    func makeWebPlayer(url: String) -> AnyView {
        AnyView(WebPlayerView(url: url))
    }
}
