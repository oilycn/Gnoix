//
//  LanguageManager.swift
//  Gnoix
//
//  应用多语言与国际化管理器 (支持跟随系统与端内即时语言切换)
//

import SwiftUI
import ObjectiveC

extension Notification.Name {
    public static let languageDidChange = Notification.Name("GnoixLanguageDidChangeNotification")
}

private var bundleAssociatedKey: UInt8 = 0

final class DynamicLanguageBundle: Bundle, @unchecked Sendable {
    override func localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        if LanguageManager.isCurrentlyEnglish() {
            if let translated = LanguageDictionary.lookup(key) {
                return translated
            }
        }
        if let targetBundle = objc_getAssociatedObject(self, &bundleAssociatedKey) as? Bundle {
            let res = targetBundle.localizedString(forKey: key, value: value, table: tableName)
            if res != key {
                return res
            }
        }
        return super.localizedString(forKey: key, value: value, table: tableName)
    }
}

public enum AppLanguage: String, CaseIterable, Identifiable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"
    
    public var id: String { rawValue }
    
    public var displayName: String {
        switch self {
        case .system:
            return "跟随系统 (System)"
        case .zhHans:
            return "简体中文"
        case .en:
            return "English"
        }
    }
    
    public var locale: Locale {
        switch self {
        case .system:
            return Locale.autoupdatingCurrent
        case .zhHans:
            return Locale(identifier: "zh-Hans")
        case .en:
            return Locale(identifier: "en")
        }
    }
}

@MainActor
public final class LanguageManager: ObservableObject {
    public static let shared = LanguageManager()
    
    private let userDefaultsKey = "GnoixAppSelectedLanguage"
    
    @Published public var currentLanguage: AppLanguage {
        didSet {
            UserDefaults.standard.set(currentLanguage.rawValue, forKey: userDefaultsKey)
            applyLanguage()
        }
    }
    
    @Published public var currentLocale: Locale
    
    private var bundle: Bundle = .main
    
    private init() {
        let saved = UserDefaults.standard.string(forKey: userDefaultsKey) ?? "system"
        let initialLang = AppLanguage(rawValue: saved) ?? .system
        self.currentLanguage = initialLang
        self.currentLocale = initialLang.locale
        updateBundle(for: initialLang)
    }
    
    public func setLanguage(_ language: AppLanguage) {
        self.currentLanguage = language
    }
    
    private func applyLanguage() {
        self.currentLocale = currentLanguage.locale
        updateBundle(for: currentLanguage)
        
        // 同步系统偏好
        if currentLanguage == .system {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([currentLanguage.rawValue], forKey: "AppleLanguages")
        }
        UserDefaults.standard.synchronize()
        
        // 全局广播语言变更事件
        NotificationCenter.default.post(name: .languageDidChange, object: currentLanguage)
    }
    
    private func updateBundle(for language: AppLanguage) {
        if language == .system {
            self.bundle = .main
            objc_setAssociatedObject(Bundle.main, &bundleAssociatedKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return
        }
        if let path = Bundle.main.path(forResource: language.rawValue, ofType: "lproj"),
           let langBundle = Bundle(path: path) {
            self.bundle = langBundle
            object_setClass(Bundle.main, DynamicLanguageBundle.self)
            objc_setAssociatedObject(Bundle.main, &bundleAssociatedKey, langBundle, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        } else {
            self.bundle = .main
            object_setClass(Bundle.main, DynamicLanguageBundle.self)
            objc_setAssociatedObject(Bundle.main, &bundleAssociatedKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }
    
    /// 判断当前配置是否应当呈现英文 (全局线程安全)
    public nonisolated static func isCurrentlyEnglish() -> Bool {
        let saved = UserDefaults.standard.string(forKey: "GnoixAppSelectedLanguage") ?? "system"
        if saved == "en" {
            return true
        } else if saved == "zh-Hans" {
            return false
        } else {
            let preferred = Locale.preferredLanguages.first ?? "zh"
            return !preferred.hasPrefix("zh")
        }
    }
    
    /// 提供给纯字符串/ViewModel使用的主动翻译方法 (全局线程安全)
    public nonisolated static func localized(_ key: String) -> String {
        if isCurrentlyEnglish() {
            if let translated = LanguageDictionary.lookup(key) {
                return translated
            }
        } else {
            // 简体中文直接返回中文源码
            return key
        }
        
        let saved = UserDefaults.standard.string(forKey: "GnoixAppSelectedLanguage") ?? "system"
        if saved != "system",
           let path = Bundle.main.path(forResource: saved, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            let res = bundle.localizedString(forKey: key, value: nil, table: nil)
            if res != key { return res }
        }
        return Bundle.main.localizedString(forKey: key, value: key, table: nil)
    }
}

// MARK: - 字符串快捷扩展
extension String {
    public var localized: String {
        return LanguageManager.localized(self)
    }
    
    public func localized(with arguments: CVarArg...) -> String {
        let format = LanguageManager.localized(self)
        return String(format: format, arguments: arguments)
    }
}
