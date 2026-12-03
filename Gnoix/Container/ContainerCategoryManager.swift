//
//  ContainerCategoryManager.swift
//  Gnoix
//
//  沙盒容器应用自定义分类管理器
//

import Foundation
import SwiftUI
import Combine

@MainActor
public final class ContainerCategoryManager: ObservableObject {
    public static let shared = ContainerCategoryManager()
    
    private let categoriesKey = "gnoix_container_custom_categories_v1"
    private let appCategoriesKey = "gnoix_container_app_category_map_v1"
    private let selectedFilterCategoryKey = "gnoix_container_selected_filter_category_v1"
    
    // 所有已保存的分类名列表
    @Published public var categories: [String] = []
    
    // 应用与其所属分类的映射 [AppID: CategoryName]
    @Published public var appCategoryMap: [String: String] = [:]
    
    // 列表当前选中的过滤分类（nil 或 "全部" 表示展示所有，持久化保存用户最后选择）
    @Published public var selectedFilterCategory: String? = nil {
        didSet {
            if let cat = selectedFilterCategory, !cat.isEmpty, cat != "全部" {
                UserDefaults.standard.set(cat, forKey: selectedFilterCategoryKey)
            } else {
                UserDefaults.standard.removeObject(forKey: selectedFilterCategoryKey)
            }
        }
    }
    
    private init() {
        loadData()
    }
    
    private func loadData() {
        if UserDefaults.standard.object(forKey: categoriesKey) != nil {
            self.categories = UserDefaults.standard.stringArray(forKey: categoriesKey) ?? []
        } else {
            // 仅在首次未初始化时写入预设默认实用分类，允许用户全部删除
            self.categories = ["社交", "游戏", "工具", "影音", "常用"]
            saveCategories()
        }
        
        if let savedMap = UserDefaults.standard.dictionary(forKey: appCategoriesKey) as? [String: String] {
            self.appCategoryMap = savedMap
        }
        
        if let savedFilter = UserDefaults.standard.string(forKey: selectedFilterCategoryKey), !savedFilter.isEmpty {
            self.selectedFilterCategory = savedFilter
        }
    }
    
    private func saveCategories() {
        UserDefaults.standard.set(categories, forKey: categoriesKey)
    }
    
    private func saveAppCategoryMap() {
        UserDefaults.standard.set(appCategoryMap, forKey: appCategoriesKey)
    }
    
    // MARK: - 分类管理
    
    /// 添加新的自定义分类
    @discardableResult
    public func addCategory(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard !categories.contains(trimmed) else { return false }
        
        categories.append(trimmed)
        saveCategories()
        return true
    }
    
    /// 删除分类
    public func deleteCategory(_ name: String) {
        categories.removeAll { $0 == name }
        saveCategories()
        
        // 移除关联此分类的应用记录
        var changed = false
        for (appId, cat) in appCategoryMap where cat == name {
            appCategoryMap.removeValue(forKey: appId)
            changed = true
        }
        if changed {
            saveAppCategoryMap()
        }
        
        if selectedFilterCategory == name {
            selectedFilterCategory = nil
        }
    }
    
    // MARK: - 应用分类映射
    
    /// 获取应用绑定的分类
    public func category(for appId: String) -> String? {
        return appCategoryMap[appId]
    }
    
    public func category(for app: ContainerAppItem) -> String? {
        return appCategoryMap[app.id] ?? appCategoryMap[app.folderName] ?? appCategoryMap[app.bundleId]
    }
    
    /// 设置应用的分类
    public func setCategory(_ categoryName: String?, for appId: String) {
        let trimmed = categoryName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cat = trimmed, !cat.isEmpty {
            if !categories.contains(cat) {
                categories.append(cat)
                saveCategories()
            }
            appCategoryMap[appId] = cat
        } else {
            appCategoryMap.removeValue(forKey: appId)
        }
        saveAppCategoryMap()
    }
    
    /// 设置容器应用的分类 (多重键保护)
    public func setCategory(_ categoryName: String?, for app: ContainerAppItem) {
        setCategory(categoryName, for: app.id)
        if !app.folderName.isEmpty && app.folderName != app.id {
            setCategory(categoryName, for: app.folderName)
        }
    }
    
    /// 根据当前选中的分类过滤应用列表
    public func filterApps(_ apps: [ContainerAppItem]) -> [ContainerAppItem] {
        guard let selected = selectedFilterCategory, !selected.isEmpty, selected != "全部" else {
            return apps
        }
        return apps.filter { app in
            if let cat = appCategoryMap[app.id] ?? appCategoryMap[app.folderName] ?? appCategoryMap[app.bundleId] {
                return cat == selected
            }
            return false
        }
    }
    
    /// 获取当前包含应用的有效分类名列表 (过滤掉应用数量为 0 的空分类)
    public func activeCategories(in apps: [ContainerAppItem]) -> [String] {
        return categories.filter { cat in
            apps.contains { app in
                (appCategoryMap[app.id] ?? appCategoryMap[app.folderName] ?? appCategoryMap[app.bundleId]) == cat
            }
        }
    }
}
