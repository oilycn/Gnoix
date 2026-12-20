//
//  GnoixModuleStoragePaths.swift
//  GnoixPluginKit
//
//  模块数据目录解析：
//  - iOS：保持原有沙盒 Documents / Caches 路径不变
//  - Mac Catalyst：统一收口到 ~/Library/Application Support/GnoixMac/Modules/<moduleID>
//

import Foundation

public enum GnoixModuleStoragePaths {
    /// 模块数据根目录。
    /// iOS 返回 Documents（与历史行为完全一致）；Mac Catalyst 返回 Application Support/GnoixMac/Modules/<id>。
    public static func dataDirectory(moduleID: String) -> URL {
        #if targetEnvironment(macCatalyst)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base
            .appendingPathComponent("GnoixMac", isDirectory: true)
            .appendingPathComponent("Modules", isDirectory: true)
            .appendingPathComponent(moduleID, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
        #else
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #endif
    }

    /// 模块可丢弃缓存目录。
    /// iOS 返回 Caches；Mac Catalyst 返回 Application Support/GnoixMac/Modules/<id>/Cache。
    public static func cacheDirectory(moduleID: String) -> URL {
        #if targetEnvironment(macCatalyst)
        let dir = dataDirectory(moduleID: moduleID).appendingPathComponent("Cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
        #else
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #endif
    }
}
