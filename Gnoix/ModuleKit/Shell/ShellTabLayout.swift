//
//  ShellTabLayout.swift
//  ModuleKit / Shell
//
//  底部栏布局规则（外壳与设置页共用）：
//  - 底部栏最多 5 个入口，且始终包含「设置」
//  - 超出的插件模块不再挤占底部栏，收进设置页的「更多模块」
//

import Foundation
import GnoixPluginKit

@MainActor
public enum ShellTabLayout {
    /// 底部栏最多入口数（含设置）
    public static let maxBarItems = 5

    /// 底部栏溢出时，占位在第一个槽位的“插件文件夹”虚拟页（使用 .module 避免破坏 GnoixPluginKit 稳定 ABI）
    public static let folderPage: AppLaunchPage = .module("__gnoix_folder__")

    /// 判断给定页面是否为聚合文件夹入口
    public static func isFolderPage(_ page: AppLaunchPage) -> Bool {
        page == folderPage
    }

    /// 全部可见页面：用户排序 + 所有已注册模块（按 descriptor.order）
    public static func allTabs(hasCustomPages: Bool) -> [AppLaunchPage] {
        var tabs = UserPreferencesManager.shared.effectiveVisibleTabs(hasCustomPages: hasCustomPages)
        for module in ModuleRegistry.shared.sortedModules {
            let page = AppLaunchPage(rawValue: module.descriptor.id) ?? .module(module.descriptor.id)
            if !tabs.contains(page),
               !UserPreferencesManager.shared.isTabHidden(page) {
                tabs.append(page)
            }
        }
        return tabs
    }

    /// 是否触发底部栏溢出（总入口数超过 maxBarItems 时，第 1 个入口自动变为圆形软件图标文件夹）
    public static func hasOverflow(in tabs: [AppLaunchPage]) -> Bool {
        tabs.count > maxBarItems
    }

    /// 当前是否处于底部栏溢出（第 1 槽为文件夹）状态，供 UIKit 底层 TabBar 点击拦截同步读取
    public static var isOverflowFolderActive: Bool = false

    /// 原生文件夹菜单项快照（供 UIKit 原生 UIMenu / UIPopover 实时构建，不暴露业务模块类型）
    public struct FolderMenuItem: Identifiable {
        public let id: String
        public let page: AppLaunchPage
        public let title: String
        public let iconName: String
        public let isSelected: Bool

        public init(page: AppLaunchPage, title: String, iconName: String, isSelected: Bool) {
            self.id = page.rawValue
            self.page = page
            self.title = title
            self.iconName = iconName
            self.isSelected = isSelected
        }
    }

    /// 供底层原生 UIMenu / UIPopover 实时拉取溢出模块列表
    public static var folderMenuItemsProvider: (() -> [FolderMenuItem])? = nil

    /// 供底层原生 UIMenu / UIPopover 选中模块后回调宿主切换页面
    public static var onSelectFolderPage: ((AppLaunchPage) -> Void)? = nil

    /// 底部导航栏第 1 个圆形文件夹按钮的 iOS 原生展开样式
    public enum PluginFolderPresentationStyle: String, CaseIterable, Identifiable {
        case nativeMenu = "nativeMenu"
        case nativeSheet = "nativeSheet"
        case nativePopover = "nativePopover"

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .nativeMenu: return "原生菜单（推荐）"
            case .nativeSheet: return "原生半屏抽屉"
            case .nativePopover: return "原生气泡"
            }
        }

        public var subtitle: String {
            switch self {
            case .nativeMenu: return "系统级毛玻璃/液态玻璃下拉菜单，紧贴按钮原地弹出并支持滑选"
            case .nativeSheet: return "底部滑出原生卡片，多列图标宫格，支持下拉跟手关闭"
            case .nativePopover: return "系统级带箭头毛玻璃气泡，锚定在按钮正上方展示图标宫格"
            }
        }

        public static let storageKey = "GnoixPluginFolderPresentationStyle"
        public static let changedNotification = Notification.Name("GnoixPluginFolderStyleChanged")

        public static var current: PluginFolderPresentationStyle {
            get {
                let raw = UserDefaults.standard.string(forKey: storageKey) ?? ""
                return PluginFolderPresentationStyle(rawValue: raw) ?? .nativeMenu
            }
            set {
                UserDefaults.standard.set(newValue.rawValue, forKey: storageKey)
                NotificationCenter.default.post(name: changedNotification, object: nil)
            }
        }
    }

    /// 底部栏实际展示的入口（≤5，含设置）：
    /// - 未溢出：直接平铺全部入口
    /// - 已溢出：第 1 个为圆形软件图标「文件夹」，中间展示前 (maxBarItems - 2) 个主入口，末尾为「设置」
    public static func barTabs(from tabs: [AppLaunchPage]) -> [AppLaunchPage] {
        let settings = tabs.contains(.settings) ? [AppLaunchPage.settings] : []
        let content = tabs.filter { $0 != .settings }
        if tabs.count <= maxBarItems {
            isOverflowFolderActive = false
            return content + settings
        }
        isOverflowFolderActive = true
        let directContentCount = max(maxBarItems - settings.count - 1, 1)
        return [folderPage] + Array(content.prefix(directContentCount)) + settings
    }

    /// 超出底部栏上限、收进第一个「插件文件夹」的页面
    public static func overflowTabs(from tabs: [AppLaunchPage]) -> [AppLaunchPage] {
        guard tabs.count > maxBarItems else { return [] }
        let hasSettings = tabs.contains(.settings)
        let content = tabs.filter { $0 != .settings }
        let directContentCount = max(maxBarItems - (hasSettings ? 1 : 0) - 1, 1)
        return Array(content.dropFirst(directContentCount))
    }
}
