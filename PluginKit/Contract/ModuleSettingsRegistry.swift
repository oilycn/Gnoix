//
//  ModuleSettingsRegistry.swift
//  ModuleKit
//
//  模块设置入口注册表。
//  外壳设置页动态列出"各模块自己的设置"，不再硬编码任何具体模块的设置页。
//

import SwiftUI

/// 模块设置项（外壳负责渲染入口行，模块负责内容）
public struct ModuleSettingsEntry: Identifiable {
    /// 唯一标识：同一个模块可以注册多个设置项（如"影视源"与"直播源"），
    /// 因此 id 不能只用 moduleID，否则 ForEach 会把重复 id 的行丢掉。
    public let id: String
    public let moduleID: String
    public let title: String
    public let iconSystemName: String
    /// 入口行图标底色（模块自带，外壳不再猜）
    public let tintColor: Color
    /// 徽标数字（如源数量），nil 则不显示
    public let badgeCount: (@MainActor () -> Int?)?
    public let destination: @MainActor () -> AnyView

    public init(
        id: String? = nil,
        moduleID: String,
        title: String,
        iconSystemName: String,
        tintColor: Color,
        badgeCount: (@MainActor () -> Int?)? = nil,
        destination: @escaping @MainActor () -> AnyView
    ) {
        self.id = id ?? "\(moduleID).\(title)"
        self.moduleID = moduleID
        self.title = title
        self.iconSystemName = iconSystemName
        self.tintColor = tintColor
        self.badgeCount = badgeCount
        self.destination = destination
    }
}

@MainActor
public final class ModuleSettingsRegistry {
    public static let shared = ModuleSettingsRegistry()

    private var entriesByModule: [String: [ModuleSettingsEntry]] = [:]

    private init() {}

    public func register(_ entry: ModuleSettingsEntry) {
        entriesByModule[entry.moduleID, default: []].append(entry)
    }

    /// 按模块注册顺序展开所有设置项
    public var allEntries: [ModuleSettingsEntry] {
        let orderedIDs = ModuleRegistry.shared.sortedModules.map(\.id)
        var result: [ModuleSettingsEntry] = []
        for id in orderedIDs {
            result.append(contentsOf: entriesByModule[id] ?? [])
        }
        // 未在注册表里的模块（异常情况）追加到末尾，避免入口丢失
        for (id, entries) in entriesByModule where !orderedIDs.contains(id) {
            result.append(contentsOf: entries)
        }
        return result
    }

    public func entries(for moduleID: String) -> [ModuleSettingsEntry] {
        entriesByModule[moduleID] ?? []
    }

    public func reset() {
        entriesByModule.removeAll()
    }
}
