//
//  LCContainerModuleBridge.swift
//  LCContainerModule
//
//  Gnoix 内置官方 LiveContainer 容器模块的薄桥接层。
//  官方源码统一从 Vendor/LiveContainer/LiveContainerSwiftUI 同步，
//  本文件及同目录下的桥接代码由 Gnoix 维护，避免修改上游源码。
//

import Combine
import Foundation
import UIKit

/// Gnoix 宿主向官方 LiveContainer 容器模块提供的薄适配接口。
/// 证书、启动、签名、日志等宿主能力全部经此注入，容器模块不直接依赖 Gnoix 业务类型。
public protocol LCContainerHostBridge: AnyObject {
    /// 读取当前宿主配置的免 JIT 证书 P12 数据。
    func lcCertificateData() -> Data?
    /// 读取当前宿主配置的免 JIT 证书密码。
    func lcCertificatePassword() -> String?
    /// LC 官方签名入口统一回退到 Gnoix 的 ZSignBridge 签名。
    func lcSignAppBundle(atPath path: String, completion: @escaping (Bool, NSError?) -> Void) -> Progress?
    func lcSignMachOFiles(atPaths paths: [String], completion: @escaping (Bool, NSError?) -> Void) -> Progress?
    /// 由宿主接管容器应用启动（沿用 Gnoix 现有签名、Tweak、JIT 与多任务链路）。
    func lcLaunchApp(
        folderName: String,
        dataUUID: String?,
        multitask: Bool
    ) -> (success: Bool, errorMessage: String?)
    /// 启动前预检失败等同步错误提示。
    func lcPresentError(_ message: String)
    /// 写入容器启动日志。
    func lcLog(_ message: String)
}

/// 桥接实例弱引用盒子（供 ObjC Runtime Hook 读取，不延长宿主适配器生命周期）。
final class LCContainerBridgeBox {
    static let shared = LCContainerBridgeBox()
    weak var bridge: LCContainerHostBridge?
    private init() {}
}

/// 替代上游 App/AppDelegate.swift 的宿主场景代理占位：
/// 官方 LC 视图源文件编译时依赖该类型，Gnoix 由自己的 GnoixSceneDelegate 管理窗口。
final class SceneDelegate: NSObject, UIWindowSceneDelegate, ObservableObject {
    var window: UIWindow?
}

/// 官方 LiveContainer 容器模块对 Gnoix 壳暴露的唯一入口。
@MainActor
public enum GnoixLCContainerRuntime {
    private static var configured = false

    /// 注册宿主桥并挂载官方 LC 与 Gnoix 之间的桥接 Hook（幂等，不阻塞启动）。
    public static func configure(bridge: LCContainerHostBridge) {
        let firstConfiguration = !configured
        LCContainerBridgeBox.shared.bridge = bridge
        LCContainerModuleHooks.installIfNeeded()
        configured = true
        if firstConfiguration {
            bridge.lcLog("[LCContainerModule] 官方 LiveContainer 容器模块桥接已就绪")
        }
    }

}
