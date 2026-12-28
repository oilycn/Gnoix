//
//  GnoixLocalIPABridge.swift
//  Gnoix
//
//  插件 ↔ 宿主本地 IPA 安装桥：
//  AppStorePlugin 等插件完成脱壳后，可通过 NSClassFromString("GnoixLocalIPABridge")
//  调用 handleLocalIPA:，把 IPA 交给宿主弹出「沙盒容器 / 自签桌面」安装目标选择。
//

import Foundation
import UIKit

@objc(GnoixLocalIPABridge)
final class GnoixLocalIPABridge: NSObject {
    @objc static func handleLocalIPA(_ url: URL) {
        Task { @MainActor in
            AutoSignManager.shared.requestInstallTargetSelection(forLocalIPA: url)
        }
    }
}
