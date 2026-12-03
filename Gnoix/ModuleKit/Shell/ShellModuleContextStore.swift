//
//  ShellModuleContextStore.swift
//  ModuleKit / Shell
//
//  为每个模块构造并缓存 GnoixModuleContext。
//  放在外壳侧，保证模块拿到的服务实例稳定（目录、日志 tag 不会每次重建）。
//

import Foundation
import GnoixPluginKit
import SwiftUI

@MainActor
public final class ShellModuleContextStore {
    public static let shared = ShellModuleContextStore()

    private var cache: [String: GnoixModuleContext] = [:]

    private init() {}

    /// 取（或首次构造）某模块的上下文
    public func context(for moduleID: String) -> GnoixModuleContext {
        if let existing = cache[moduleID] {
            return existing
        }

        let storage: GnoixStorageProviding
        do {
            storage = try ShellStorageService(moduleID: moduleID)
        } catch {
            SystemLogManager.shared.log(
                "模块 \(moduleID) 存储目录创建失败：\(error.localizedDescription)",
                level: .error,
                tag: "ModuleShell"
            )
            // 兜底：退化到临时目录，保证模块仍可运行（数据不持久）
            storage = ShellStorageService.fallback(moduleID: moduleID)
        }

        let context = GnoixModuleContext(
            moduleID: moduleID,
            preferences: ShellPreferencesService(moduleID: moduleID),
            theme: ShellThemeService(),
            storage: storage,
            network: ShellNetworkService(),
            logger: ShellLogService(moduleID: moduleID)
        )
        cache[moduleID] = context
        return context
    }

    public func invalidate(moduleID: String) {
        cache.removeValue(forKey: moduleID)
    }
}

extension ShellStorageService {
    /// 仅用于目录创建失败时的降级实现
    static func fallback(moduleID: String) -> ShellStorageService {
        ShellStorageService(uncheckedDataDirectory: FileManager.default.temporaryDirectory
            .appendingPathComponent("Modules", isDirectory: true)
            .appendingPathComponent(moduleID, isDirectory: true))
    }
}
