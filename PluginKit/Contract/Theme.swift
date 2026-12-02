//
//  Theme.swift
//  PluginKit / Contract
//
//  主题基础枚举（原在 Core 的 NavigationPreferences.swift 中）。
//  契约层的 ThemeManager 需要它，且它本身是纯值类型，故下沉到契约层。
//

import Foundation

public enum Theme: String, CaseIterable, Codable {
    case light = "light"
    case dark = "dark"
    case system = "system"
    
    public var displayName: String {
        switch self {
        case .light: return "浅色"
        case .dark: return "深色"
        case .system: return "自动"
        }
    }
    
    public var iconName: String {
        switch self {
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        case .system: return "circle.lefthalf.filled"
        }
    }
}
