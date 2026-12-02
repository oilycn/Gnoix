import Foundation
import Combine
import UIKit

public class UserPreferencesManager: ObservableObject {
    public static let shared = UserPreferencesManager()
    
    @Published public var preferences: UserPreferences
    @Published private(set) var reduceTransparency: Bool
    
    private let userDefaults = UserDefaults.standard
    private let preferencesKey = "Gnoix_UserPreferences"
    private let legacyPreferencesKey = "WFTV_UserPreferences"
    private let reduceTransparencyKey = "Gnoix_ReduceTransparency"
    private let legacyReduceTransparencyKey = "WFTV_ReduceTransparency"
    private let cacheCleanupQueue = DispatchQueue(label: "cn.oily.gnoix.cache.cleanup", qos: .utility)
    
    public init() {
        let prefData = userDefaults.data(forKey: preferencesKey) ?? userDefaults.data(forKey: legacyPreferencesKey)
        if let data = prefData,
           let decodedPreferences = try? JSONDecoder().decode(UserPreferences.self, from: data) {
            self.preferences = decodedPreferences
            if userDefaults.data(forKey: preferencesKey) == nil {
                userDefaults.set(data, forKey: preferencesKey)
            }
        } else {
            self.preferences = UserPreferences()
        }
        
        if userDefaults.object(forKey: reduceTransparencyKey) != nil {
            self.reduceTransparency = userDefaults.bool(forKey: reduceTransparencyKey)
        } else {
            self.reduceTransparency = userDefaults.bool(forKey: legacyReduceTransparencyKey)
        }
        
        // 一次性迁移：将旧版强制锁定的起播自动全屏迁移为默认竖屏小窗口，后续完全尊重用户自主设置
        let autoFullscreenMigrationKey = "Gnoix_AutoFullscreenDefaultPortrait_v2"
        if !userDefaults.bool(forKey: autoFullscreenMigrationKey) {
            self.preferences.autoFullScreenOnPlay = false
            userDefaults.set(true, forKey: autoFullscreenMigrationKey)
            if let encoded = try? JSONEncoder().encode(self.preferences) {
                userDefaults.set(encoded, forKey: preferencesKey)
            }
        }
    }
    
    // MARK: - Save Preferences
    private func savePreferences() {
        if let encoded = try? JSONEncoder().encode(preferences) {
            userDefaults.set(encoded, forKey: preferencesKey)
        }
    }
    
    // MARK: - Auto Play
    public func setAutoPlay(_ enabled: Bool) {
        preferences.autoPlay = enabled
        savePreferences()
    }
    
    // MARK: - Auto Full Screen On Play
    public func setAutoFullScreenOnPlay(_ enabled: Bool) {
        preferences.autoFullScreenOnPlay = enabled
        savePreferences()
    }
    
    // MARK: - Video Quality
    public func setVideoQuality(_ quality: VideoQuality) {
        preferences.quality = quality
        savePreferences()
    }
    
    // MARK: - Theme
    public func setTheme(_ theme: Theme) {
        preferences.theme = theme
        savePreferences()
    }
    
    // MARK: - Selected Source
    public func setSelectedSourceId(_ sourceId: UUID?) {
        preferences.selectedSourceId = sourceId
        savePreferences()
    }
    
    // MARK: - Selected Category
    public func setSelectedCategoryId(_ categoryId: String?) {
        preferences.selectedCategoryId = categoryId
        savePreferences()
    }
    
    // MARK: - Selected Custom Web Page
    public func setSelectedCustomWebPageId(_ pageId: UUID?) {
        preferences.selectedCustomWebPageId = pageId
        savePreferences()
    }
    
    // MARK: - OS Version & Detached Tab Support
    public static var isDetachedTabSupported: Bool {
        return false // 已彻底弃用外置独立按钮，全面回归稳定原生系统导航
    }

    public var effectiveLaunchPage: AppLaunchPage {
        let hasCustom = !enabledCustomWebPages.isEmpty
        let visible = effectiveVisibleTabs(hasCustomPages: hasCustom)
        // 优先使用用户在设置中显式指定的默认进入页面
        if visible.contains(preferences.defaultLaunchPage) {
            return preferences.defaultLaunchPage
        }
        if visible.contains(.container) {
            return .container
        }
        return visible.first ?? .container
    }

    // MARK: - Default Launch Page
    public func setDefaultLaunchPage(_ page: AppLaunchPage) {
        let targetPage = (page == .customWeb) ? .container : page
        preferences.defaultLaunchPage = targetPage
        if preferences.hiddenTabs.contains(targetPage) {
            preferences.hiddenTabs.removeAll { $0 == targetPage }
        }
        savePreferences()
    }

    // MARK: - Bottom Tab Bar Customization
    public var normalizedTabBarOrder: [AppLaunchPage] {
        UserPreferences.normalizedTabOrder(preferences.tabBarOrder)
    }

    /// 当前实际可用的全部页面（宿主核心页 + 已加载注册的任意插件页，不含未安装的插件）
    public var availableTabs: [AppLaunchPage] {
        var result = normalizedTabBarOrder.filter { page in
            if page == .customWeb { return false }
            if page.isHostBuiltIn { return true }
            return ModuleDescriptorCatalog.shared.descriptor(for: page.rawValue) != nil
        }
        // 把已注册但尚未出现在 tabBarOrder 中的任意新插件追加到设置页之前
        let settingsIdx = result.firstIndex(of: .settings) ?? result.endIndex
        var insertOffset = 0
        for desc in ModuleDescriptorCatalog.shared.allDescriptors {
            let page = AppLaunchPage(rawValue: desc.id) ?? .module(desc.id)
            if !result.contains(page) {
                result.insert(page, at: settingsIdx + insertOffset)
                insertOffset += 1
            }
        }
        return result
    }

    public func isTabHidden(_ page: AppLaunchPage) -> Bool {
        guard page != .settings else { return false }
        return preferences.hiddenTabs.contains(page)
    }

    public func isTabVisible(_ page: AppLaunchPage, hasCustomPages: Bool) -> Bool {
        if page == .customWeb {
            return false
        }
        // 非宿主内置页面（所有插件模块）仅在已加载注册时展示，确保纯净宿主无空壳 Tab
        if !page.isHostBuiltIn {
            guard ModuleDescriptorCatalog.shared.descriptor(for: page.rawValue) != nil else {
                return false
            }
        }
        return !isTabHidden(page)
    }

    public func effectiveVisibleTabs(hasCustomPages: Bool) -> [AppLaunchPage] {
        let filtered = availableTabs.filter { isTabVisible($0, hasCustomPages: hasCustomPages) }
        if filtered.isEmpty {
            return [.settings]
        }
        return filtered
    }

    public func setTabHidden(_ hidden: Bool, for page: AppLaunchPage) {
        guard page != .settings else { return }

        if hidden {
            // 至少保留一个除“设置”之外的当前可用页面可见
            let remainingNonSettings = availableTabs.filter {
                $0 != .settings && $0 != page && !preferences.hiddenTabs.contains($0)
            }
            guard !remainingNonSettings.isEmpty else { return }

            if !preferences.hiddenTabs.contains(page) {
                preferences.hiddenTabs.append(page)
            }
            if preferences.detachedTab == page {
                preferences.detachedTab = nil
            }
            if preferences.defaultLaunchPage == page {
                let hasCustom = !enabledCustomWebPages.isEmpty
                preferences.defaultLaunchPage = effectiveVisibleTabs(hasCustomPages: hasCustom).first ?? .container
            }
        } else {
            preferences.hiddenTabs.removeAll { $0 == page }
        }
        savePreferences()
    }

    public func updateTabBarOrder(_ newOrder: [AppLaunchPage]) {
        preferences.tabBarOrder = UserPreferences.normalizedTabOrder(newOrder)
        savePreferences()
    }

    public func moveTab(from source: IndexSet, to destination: Int) {
        var currentOrder = availableTabs
        // 手动执行 IndexSet 移动，不依赖 SwiftUI Import
        let movingItems = source.sorted().map { currentOrder[$0] }
        for index in source.sorted(by: >) {
            currentOrder.remove(at: index)
        }
        let adjustedDestination = destination - source.filter { $0 < destination }.count
        let clampedDestination = max(0, min(adjustedDestination, currentOrder.count))
        currentOrder.insert(contentsOf: movingItems, at: clampedDestination)
        updateTabBarOrder(currentOrder)
    }

    public func moveTab(_ page: AppLaunchPage, offset: Int) {
        var currentOrder = availableTabs
        guard let currentIndex = currentOrder.firstIndex(of: page) else { return }
        let targetIndex = max(0, min(currentIndex + offset, currentOrder.count - 1))
        guard targetIndex != currentIndex else { return }
        let item = currentOrder.remove(at: currentIndex)
        currentOrder.insert(item, at: targetIndex)
        updateTabBarOrder(currentOrder)
    }

    public func setDetachedTab(_ page: AppLaunchPage?) {
        preferences.detachedTab = page
        if let page = page {
            preferences.hiddenTabs.removeAll { $0 == page }
        }
        savePreferences()
    }

    public func resetTabBarCustomization() {
        preferences.tabBarOrder = AppLaunchPage.allCases
        preferences.hiddenTabs = []
        preferences.detachedTab = nil
        savePreferences()
    }
    
    // MARK: - Cache Management
    public func clearCache(completion: (() -> Void)? = nil) {
        cacheCleanupQueue.async {
            // 清理URLCache
            URLCache.shared.removeAllCachedResponses()
            
            // 清理应用临时导出目录与历史遗留导出文件
            let tempDirectory = FileManager.default.temporaryDirectory
            let legacyFileNames = Set(["book.txt", "book.epub"])
            do {
                let tempFiles = try FileManager.default.contentsOfDirectory(at: tempDirectory, includingPropertiesForKeys: nil)
                for file in tempFiles {
                    let fileName = file.lastPathComponent.lowercased()
                    let shouldRemove =
                        file == AppTempPaths.exportDirectoryURL ||
                        fileName.hasPrefix("wftv_") ||
                        legacyFileNames.contains(fileName)
                    if shouldRemove {
                        try? FileManager.default.removeItem(at: file)
                    }
                }
            } catch {
                print("清理缓存失败: \(error)")
            }

            DispatchQueue.main.async {
                completion?()
            }
        }
    }
    
    // MARK: - Cache Size
    public func getCacheSize() -> String {
        let cacheSize = URLCache.shared.currentDiskUsage
        return ByteCountFormatter.string(fromByteCount: Int64(cacheSize), countStyle: .file)
    }
    
    // MARK: - Custom Web Pages
    public func addCustomWebPage(_ webPage: CustomWebPage) {
        preferences.customWebPages.append(webPage)
        savePreferences()
    }
    
    public func removeCustomWebPage(_ webPage: CustomWebPage) {
        preferences.customWebPages.removeAll { $0.id == webPage.id }
        savePreferences()
    }
    
    public func updateCustomWebPage(_ webPage: CustomWebPage) {
        if let index = preferences.customWebPages.firstIndex(where: { $0.id == webPage.id }) {
            preferences.customWebPages[index] = webPage
            savePreferences()
        }
    }
    
    public func toggleCustomWebPageEnabled(_ webPage: CustomWebPage) {
        if let index = preferences.customWebPages.firstIndex(where: { $0.id == webPage.id }) {
            preferences.customWebPages[index].isEnabled.toggle()
            savePreferences()
        }
    }
    
    public var enabledCustomWebPages: [CustomWebPage] {
        return preferences.customWebPages.filter { $0.isEnabled }
    }
    
    public var selectedCustomWebPage: CustomWebPage? {
        if let selectedId = preferences.selectedCustomWebPageId,
           let matched = enabledCustomWebPages.first(where: { $0.id == selectedId }) {
            return matched
        }
        return enabledCustomWebPages.first
    }
    
    @discardableResult
    public func mergeCustomWebPages(_ pages: [CustomWebPage]) -> (added: Int, updated: Int) {
        guard !pages.isEmpty else { return (0, 0) }
        var added = 0
        var updated = 0
        
        for page in pages {
            let trimmedURL = page.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let trimmedName = page.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedURL.isEmpty || !trimmedName.isEmpty else { continue }
            
            if let index = preferences.customWebPages.firstIndex(where: {
                $0.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == trimmedURL ||
                (!trimmedName.isEmpty && $0.name == trimmedName)
            }) {
                preferences.customWebPages[index].name = page.name
                preferences.customWebPages[index].url = page.url
                preferences.customWebPages[index].isEnabled = page.isEnabled
                updated += 1
            } else {
                preferences.customWebPages.append(page)
                added += 1
            }
        }
        
        if added > 0 || updated > 0 {
            savePreferences()
        }
        return (added, updated)
    }
    
    // MARK: - Local Book Parse Mode
    public var useLocalBookParse: Bool {
        return preferences.useLocalBookParse
    }
    
    public func setLocalBookParse(_ enabled: Bool) {
        preferences.useLocalBookParse = enabled
        savePreferences()
    }


    // MARK: - Transparency
    public var shouldReduceTransparency: Bool {
        reduceTransparency || UIAccessibility.isReduceTransparencyEnabled
    }

    public func setReduceTransparency(_ enabled: Bool) {
        guard reduceTransparency != enabled else { return }
        reduceTransparency = enabled
        userDefaults.set(enabled, forKey: reduceTransparencyKey)
    }

    public static func shouldReduceTransparencyFromStorage() -> Bool {
        let storedReduceTransparency = UserDefaults.standard.bool(forKey: "WFTV_ReduceTransparency")
        return storedReduceTransparency || UIAccessibility.isReduceTransparencyEnabled
    }
}
