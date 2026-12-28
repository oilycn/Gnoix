//
//  ModuleBackup.swift
//  PluginKit / Contract
//
//  模块备份契约。
//
//  宿主**不认识任何模块的数据结构**：整机备份只保存每个模块自报的 JSON 片段，
//  恢复时再原样交还给对应模块解析。这样 Core 里不会出现 Video / BookSource 这类领域类型。
//

import Foundation

@MainActor
public protocol GnoixModuleBackupProviding: AnyObject {
    /// 导出本模块数据（必须 JSON 可序列化）；返回 nil 表示无数据
    func exportBackup() -> [String: Any]?

    /// 尝试把一段外部数据当作本模块的配置导入。
    /// - Parameters:
    ///   - data: 原始文件内容（可能是整包备份，也可能是单独的本模块配置）
    ///   - merge: true 表示合并，false 表示覆盖
    /// - Returns: 导入成功时返回人类可读的摘要；返回 nil 表示"这不是我的格式"
    func importBackup(_ data: Data, merge: Bool) -> String?
}

@MainActor
public final class ModuleBackupRegistry {
    public static let shared = ModuleBackupRegistry()

    private var providers: [String: GnoixModuleBackupProviding] = [:]

    private init() {}

    public func register(_ provider: GnoixModuleBackupProviding, for moduleID: String) {
        providers[moduleID] = provider
    }

    public var moduleIDs: [String] {
        ModuleRegistry.shared.sortedModules.map(\.id).filter { providers[$0] != nil }
    }

    /// 收集所有模块的备份片段（moduleID → JSON 字符串）
    public func exportAll() -> [String: String] {
        var result: [String: String] = [:]
        for id in moduleIDs {
            guard let provider = providers[id],
                  let payload = provider.exportBackup(),
                  JSONSerialization.isValidJSONObject(payload),
                  let data = try? JSONSerialization.data(withJSONObject: payload),
                  let text = String(data: data, encoding: .utf8) else { continue }
            result[id] = text
        }
        return result
    }

    /// 恢复：优先按模块片段分发；没有片段时（旧版备份）把整包原始数据交给每个模块自行认领
    public func restore(payloads: [String: String], rawBackup: Data?, merge: Bool) -> [String] {
        var messages: [String] = []

        for id in moduleIDs {
            guard let provider = providers[id] else { continue }
            if let text = payloads[id], let data = text.data(using: .utf8) {
                if let msg = provider.importBackup(data, merge: merge) {
                    messages.append(msg)
                }
            }
        }

        // 旧版备份没有 modulePayloads：把原始 JSON 交给每个模块自己认领
        if payloads.isEmpty, let rawBackup {
            for id in moduleIDs {
                guard let provider = providers[id] else { continue }
                if let msg = provider.importBackup(rawBackup, merge: merge) {
                    messages.append(msg)
                }
            }
        }

        return messages
    }
}

// MARK: - 宿主迁移清单注册表（插件自报需迁移的目录 / 文件 / UserDefaults 前缀）

public struct GnoixModuleMigrationSpec: Sendable, Equatable {
    public let documentsFolders: [String]
    public let documentsRootFiles: [String]
    public let defaultsPrefixes: [String]

    public init(
        documentsFolders: [String] = [],
        documentsRootFiles: [String] = [],
        defaultsPrefixes: [String] = []
    ) {
        self.documentsFolders = documentsFolders
        self.documentsRootFiles = documentsRootFiles
        self.defaultsPrefixes = defaultsPrefixes
    }
}

/// 线程安全的迁移清单注册表：插件可在主线程注册，宿主迁移服务可在后台线程汇总读取。
public final class ModuleMigrationRegistry: @unchecked Sendable {
    public static let shared = ModuleMigrationRegistry()

    private let lock = NSLock()
    private var specs: [String: GnoixModuleMigrationSpec] = [:]

    private init() {}

    public func register(_ spec: GnoixModuleMigrationSpec, for moduleID: String) {
        lock.lock()
        specs[moduleID] = spec
        lock.unlock()
    }

    public func unregister(for moduleID: String) {
        lock.lock()
        specs.removeValue(forKey: moduleID)
        lock.unlock()
    }

    public func aggregatedSpec() -> GnoixModuleMigrationSpec {
        lock.lock()
        let values = specs.keys.sorted().compactMap { specs[$0] }
        lock.unlock()

        var folders: [String] = []
        var rootFiles: [String] = []
        var prefixes: [String] = []
        var seenFolders = Set<String>()
        var seenFiles = Set<String>()
        var seenPrefixes = Set<String>()

        for spec in values {
            for f in spec.documentsFolders where seenFolders.insert(f).inserted {
                folders.append(f)
            }
            for f in spec.documentsRootFiles where seenFiles.insert(f).inserted {
                rootFiles.append(f)
            }
            for p in spec.defaultsPrefixes where seenPrefixes.insert(p).inserted {
                prefixes.append(p)
            }
        }
        return GnoixModuleMigrationSpec(
            documentsFolders: folders,
            documentsRootFiles: rootFiles,
            defaultsPrefixes: prefixes
        )
    }
}
