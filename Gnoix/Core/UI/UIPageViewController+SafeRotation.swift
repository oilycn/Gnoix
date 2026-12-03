//
//  UIPageViewController+SafeRotation.swift
//  Core / UI
//
//  UIPageViewController 在 viewControllers 为空时旋转会触发断言崩溃。
//  这是通用 UIKit 防护，放在外壳 Core，供所有模块共用。
//

import UIKit

extension UIPageViewController {
    private static var didSwizzlePageRotation = false

    @MainActor
    public static func enableSafePageRotation() {
        guard !didSwizzlePageRotation else { return }
        didSwizzlePageRotation = true
        let origSel = NSSelectorFromString("willAnimateRotationToInterfaceOrientation:duration:")
        let swizSel = #selector(UIPageViewController.gnoix_safe_willAnimateRotation(to:duration:))
        guard let origMethod = class_getInstanceMethod(UIPageViewController.self, origSel),
              let swizMethod = class_getInstanceMethod(UIPageViewController.self, swizSel) else {
            return
        }
        method_exchangeImplementations(origMethod, swizMethod)
    }

    @objc func gnoix_safe_willAnimateRotation(to orientation: UIInterfaceOrientation, duration: TimeInterval) {
        if self.viewControllers?.isEmpty ?? true {
            NSLog("[UIPageViewController] 🛡️ 拦截 viewControllers 为空时的转屏断言崩溃 (No view controllers)")
            return
        }
        gnoix_safe_willAnimateRotation(to: orientation, duration: duration)
    }
}
