import Foundation

/// 兼容当前 LiveContainer 源码未向 Swift 暴露 `UserDefaults.lcShared()` / `lcAppUrlScheme()` 的编译缺口。
/// 运行时优先走 ObjC 分类方法（宿主侧仍由 GnoixMultitaskPluginBridge 重定向到标准 defaults），
/// 找不到时回退标准 defaults，保证 LCContainerModule 可正常编译。
extension UserDefaults {
    static func lcShared() -> UserDefaults {
        let selector = NSSelectorFromString("lcSharedDefaults")
        if UserDefaults.responds(to: selector),
           let value = (UserDefaults.self as AnyObject).perform(selector)?.takeUnretainedValue() as? UserDefaults {
            return value
        }
        return .standard
    }

}
