//
//  LCContainerModuleHooks.swift
//  LCContainerModule
//
//  用 Objective-C Runtime 在 Gnoix 桥接层接管官方 LC 容器的宿主能力，
//  不改动 Vendor/LiveContainer 上游源码：
//   1. LCUtils.certificateData / LCSharedUtils.certificatePassword → Gnoix 现有证书存储；
//   2. LCSharedUtils.launchToGuestAppWithClassicMode: / LCUtils.launchMultitaskGuestApp:completionHandler:
//      → 交给 GnoixContainerManager，沿用现有签名 / 插件 / JIT / 多任务链路。
//

import Foundation
import ObjectiveC

enum LCContainerModuleHooks {
    private static var installed = false
    private static var internalRelaunchDepth = 0
    private static let relaunchLock = NSLock()

    /// 标记当前调用来自 Gnoix 自身的宿主自启唤醒（LCMachOHelper.relaunchHostApp），
    /// 此时必须放行官方实现，避免被启动 Hook 递归接管。
    static func setInternalRelaunch(_ active: Bool) {
        relaunchLock.lock()
        defer { relaunchLock.unlock() }
        if active {
            internalRelaunchDepth += 1
        } else if internalRelaunchDepth > 0 {
            internalRelaunchDepth -= 1
        }
    }

    static var isInternalRelaunch: Bool {
        relaunchLock.lock()
        defer { relaunchLock.unlock() }
        return internalRelaunchDepth > 0
    }

    static func installIfNeeded() {
        guard !installed else { return }
        installed = true

        installCertificateHooks()
        installLaunchHooks()
        installSigningHooks()
    }

    // MARK: - 证书桥接

    private static func installCertificateHooks() {
        if let lcUtilsClass = NSClassFromString("LCUtils") {
            let selector = NSSelectorFromString("certificateData")
            if let method = class_getClassMethod(lcUtilsClass, selector) {
                let block: @convention(block) (AnyObject) -> NSData? = { _ in
                    LCContainerBridgeBox.shared.bridge?.lcCertificateData() as NSData?
                }
                method_setImplementation(method, imp_implementationWithBlock(block as Any))
            }
        }

        if let sharedUtilsClass = NSClassFromString("LCSharedUtils") {
            let selector = NSSelectorFromString("certificatePassword")
            if let method = class_getClassMethod(sharedUtilsClass, selector) {
                let block: @convention(block) (AnyObject) -> NSString? = { _ in
                    LCContainerBridgeBox.shared.bridge?.lcCertificatePassword() as NSString?
                }
                method_setImplementation(method, imp_implementationWithBlock(block as Any))
            }
        }
    }

    // MARK: - 签名桥接（LC 官方签名入口 -> Gnoix ZSignBridge）

    private static func installSigningHooks() {
        guard let lcUtilsClass = NSClassFromString("LCUtils") else { return }

        // 兼容上游 0f09479 重命名后的新选择器与旧版 ZSign 选择器
        let appSelectorNames = [
            "signAppBundleWithURL:completionHandler:",
            "signAppBundleWithZSign:completionHandler:",
        ]
        for selectorName in appSelectorNames {
            let appSelector = NSSelectorFromString(selectorName)
            guard let method = class_getClassMethod(lcUtilsClass, appSelector) else { continue }
            let block: @convention(block) (
                AnyObject,
                NSURL,
                @escaping (Bool, NSError?) -> Void
            ) -> Progress? = { _, url, completion in
                guard let bridge = LCContainerBridgeBox.shared.bridge else {
                    completion(false, NSError(domain: "GnoixLCContainer", code: 503, userInfo: [NSLocalizedDescriptionKey: "容器宿主桥接不可用"]))
                    return nil
                }
                return bridge.lcSignAppBundle(atPath: url.path ?? "", completion: completion)
            }
            method_setImplementation(method, imp_implementationWithBlock(block as Any))
        }

        let filesSelectorNames = [
            "signFilesWithURLs:completionHandler:",
            "signFilesWithZSignWithURLs:completionHandler:",
        ]
        for selectorName in filesSelectorNames {
            let filesSelector = NSSelectorFromString(selectorName)
            guard let method = class_getClassMethod(lcUtilsClass, filesSelector) else { continue }
            let block: @convention(block) (
                AnyObject,
                NSArray,
                @escaping (Bool, NSError?) -> Void
            ) -> Progress? = { _, urls, completion in
                guard let bridge = LCContainerBridgeBox.shared.bridge else {
                    completion(false, NSError(domain: "GnoixLCContainer", code: 503, userInfo: [NSLocalizedDescriptionKey: "容器宿主桥接不可用"]))
                    return nil
                }
                let paths = (urls as? [URL])?.compactMap { $0.path } ?? (urls as? [String]) ?? []
                return bridge.lcSignMachOFiles(atPaths: paths, completion: completion)
            }
            method_setImplementation(method, imp_implementationWithBlock(block as Any))
        }
    }

    // MARK: - 启动桥接

    private static func installLaunchHooks() {
        // 单开（经典）启动：LCAppModel.runApp 会先写入 selected / selectedContainer，
        // 然后调用 +[LCSharedUtils launchToGuestAppWithClassicMode:] 让宿主以客态重启。
        if let sharedUtilsClass = NSClassFromString("LCSharedUtils") {
            let selector = NSSelectorFromString("launchToGuestAppWithClassicMode:")
            if let method = class_getClassMethod(sharedUtilsClass, selector) {
                let originalImp = method_getImplementation(method)
                typealias OriginalFn = @convention(c) (AnyObject, Selector, UInt) -> Bool
                let originalFn = unsafeBitCast(originalImp, to: OriginalFn.self)

                let block: @convention(block) (AnyObject, UInt) -> Bool = { target, classicMode in
                    // Gnoix 自己的 LCMachOHelper.relaunchHostApp 也走此官方方法，必须原样放行。
                    if isInternalRelaunch {
                        return originalFn(target, selector, classicMode)
                    }

                    let defaults = UserDefaults.standard
                    let folderName = defaults.string(forKey: "selected") ?? ""
                    let dataUUID = defaults.string(forKey: "selectedContainer")
                    guard !folderName.isEmpty else {
                        return originalFn(target, selector, classicMode)
                    }
                    guard let bridge = LCContainerBridgeBox.shared.bridge else {
                        return originalFn(target, selector, classicMode)
                    }

                    let result = bridge.lcLaunchApp(
                        folderName: folderName,
                        dataUUID: dataUUID,
                        multitask: false
                    )
                    if !result.success {
                        bridge.lcPresentError(result.errorMessage ?? "无法启动容器应用")
                    }
                    return result.success
                }
                method_setImplementation(method, imp_implementationWithBlock(block as Any))
            }
        }

        // 多任务启动：官方 LCUtils 会拉起 LC 自己的 LiveProcess 扩展；
        // 在 Gnoix 中统一转交 GnoixMultitaskManager，沿用 Gnoix Process 与 JIT/Tweak 链路。
        if let lcUtilsClass = NSClassFromString("LCUtils") {
            let selector = NSSelectorFromString("launchMultitaskGuestApp:completionHandler:")
            if let method = class_getClassMethod(lcUtilsClass, selector) {
                let block: @convention(block) (
                    AnyObject,
                    NSString,
                    @escaping (NSNumber?, NSError?) -> Void
                ) -> Void = { _, displayNameNSString, completion in
                    let displayName = displayNameNSString as String
                    let defaults = UserDefaults.standard
                    let folderName = defaults.string(forKey: "selected") ?? ""
                    let dataUUID = defaults.string(forKey: "selectedContainer")
                    guard !folderName.isEmpty,
                          let bridge = LCContainerBridgeBox.shared.bridge else {
                        let error = NSError(
                            domain: "GnoixLCContainer",
                            code: 404,
                            userInfo: [NSLocalizedDescriptionKey: "未选择要启动的容器应用"]
                        )
                        completion(nil, error)
                        return
                    }

                    let result = bridge.lcLaunchApp(
                        folderName: folderName,
                        dataUUID: dataUUID,
                        multitask: true
                    )
                    if result.success {
                        // Gnoix 多任务会话完全由宿主管理，官方 runApp 只需一个占位 PID。
                        completion(NSNumber(value: 0), nil)
                    } else {
                        let error = NSError(
                            domain: "GnoixLCContainer",
                            code: 500,
                            userInfo: [NSLocalizedDescriptionKey: result.errorMessage ?? "无法多任务启动 \(displayName)"]
                        )
                        completion(nil, error)
                    }
                }
                method_setImplementation(method, imp_implementationWithBlock(block as Any))
            }
        }
    }
}

/// 供 GnoixHostUI 的 Objective-C 代码（LCMachOHelper.relaunchHostApp）调用，
/// 标记 Gnoix 内部的自启唤醒，避免被容器启动 Hook 递归拦截。
@_cdecl("GnoixLCContainerSetInternalRelaunch")
public func GnoixLCContainerSetInternalRelaunch(_ active: Bool) {
    LCContainerModuleHooks.setInternalRelaunch(active)
}
