//
//  ModuleEnvironmentRoot.swift
//  ModuleKit / Shell
//
//  把模块提供的环境对象统一注入到根视图，
//  使 App 入口与 SceneDelegate 都不需要 import 任何具体模块类型。
//

import SwiftUI
import GnoixPluginKit

public struct ModuleEnvironmentRoot<Content: View>: View {
    private let content: Content
    private let injected: [(id: String, object: any ObservableObject)]

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
        self.injected = ModuleRegistry.shared.aggregatedEnvironmentObjects()
    }

    public var body: some View {
        var view: AnyView = AnyView(content)
        for entry in injected {
            view = AnyView(view.environmentObject(entry.object))
        }
        return AnyView(view)
    }
}
