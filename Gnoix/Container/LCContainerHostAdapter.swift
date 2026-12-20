//
//  LCContainerHostAdapter.swift
//  Gnoix
//
//  LCContainerModule → Gnoix 宿主桥接实现。
//  所有 LC 侧能力都只转交 GnoixContainerService，保证 UI / LC 模块走同一套服务层。
//

import Foundation
import UIKit
import LCContainerModule

final class LCContainerHostAdapter {
    static let shared = LCContainerHostAdapter()

    private var didConfigure = false

    private init() {}

    /// 启动期安装 LC 桥接 Hook（幂等）；不直接加载 LC 原始界面。
    @MainActor
    func configureIfNeeded() {
        guard !didConfigure else { return }
        didConfigure = true
        GnoixLCContainerRuntime.configure(bridge: self)
    }
}

extension LCContainerHostAdapter: LCContainerHostBridge {
    func lcCertificateData() -> Data? {
        GnoixContainerService.shared.certificateData()
    }

    func lcCertificatePassword() -> String? {
        GnoixContainerService.shared.certificatePassword()
    }

    func lcSignAppBundle(
        atPath path: String,
        completion: @escaping (Bool, NSError?) -> Void
    ) -> Progress? {
        GnoixContainerService.shared.signAppBundleForLC(atPath: path, completion: completion)
    }

    func lcSignMachOFiles(
        atPaths paths: [String],
        completion: @escaping (Bool, NSError?) -> Void
    ) -> Progress? {
        GnoixContainerService.shared.signMachOFilesForLC(atPaths: paths, completion: completion)
    }

    func lcLaunchApp(
        folderName: String,
        dataUUID: String?,
        multitask: Bool
    ) -> (success: Bool, errorMessage: String?) {
        let launch: @MainActor () -> (success: Bool, errorMessage: String?) = {
            GnoixContainerService.shared.launchAppFromLCModule(
                folderName: folderName,
                dataUUID: dataUUID,
                multitask: multitask
            )
        }

        if Thread.isMainThread {
            return MainActor.assumeIsolated { launch() }
        }

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let result = launch()
                if !result.success {
                    Self.presentAlertOnMain(message: result.errorMessage ?? "无法启动容器应用")
                }
            }
        }
        return (true, nil)
    }

    func lcPresentError(_ message: String) {
        Self.presentAlertOnMain(message: message)
    }

    func lcLog(_ message: String) {
        GnoixWriteContainerBootLog(message)
    }

    private static func presentAlertOnMain(message: String) {
        let present = {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
                    ?? scene.windows.first?.rootViewController else {
                return
            }
            while let presented = top.presentedViewController {
                top = presented
            }
            let alert = UIAlertController(
                title: "容器启动失败",
                message: message,
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "好", style: .default))
            top.present(alert, animated: true)
        }

        if Thread.isMainThread {
            present()
        } else {
            DispatchQueue.main.async(execute: present)
        }
    }
}
