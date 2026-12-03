//
//  GnoixPluginManifest.swift
//  PluginKit
//
//  插件清单：每个插件是一个目录（.gnoixplugin 或 .framework 所在目录），
//  内含 manifest.json 与编译好的动态库。
//

import Foundation

public struct GnoixPluginManifest: Codable, Identifiable, Equatable {
    /// 模块 id（与内置模块冲突时插件优先）
    public let id: String
    /// 展示名
    public let name: String
    /// 插件版本（人类可读）
    public let version: String
    /// 契约版本：与宿主 `ModulePluginLoader.apiVersion` 必须一致，否则拒绝加载
    public let apiVersion: Int
    /// 插件入口类名（@objc 可见名）
    public let entryClass: String
    /// 动态库文件相对路径（相对插件目录）；nil 表示自动探测
    public let binaryPath: String?
    /// 作者/说明（可选）
    public let author: String?
    public let details: String?
    /// 插件自更新地址（可选，HTTPS）：支持聚合索引 JSON、单插件元数据 JSON 或 GitHub Releases API
    public let updateURL: String?

    public init(
        id: String,
        name: String,
        version: String,
        apiVersion: Int,
        entryClass: String,
        binaryPath: String? = nil,
        author: String? = nil,
        details: String? = nil,
        updateURL: String? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.apiVersion = apiVersion
        self.entryClass = entryClass
        self.binaryPath = binaryPath
        self.author = author
        self.details = details
        self.updateURL = updateURL
    }

    enum CodingKeys: String, CodingKey {
        case id, name, version, apiVersion, entryClass, binaryPath, author, details, updateURL
    }
}
