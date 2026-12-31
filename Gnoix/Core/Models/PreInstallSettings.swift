//
//  PreInstallSettings.swift
//  Gnoix
//
//  安装前配置模型（沙盒容器 / 主屏幕签名共用）：
//  覆盖外观（软件名/图标/版本/Bundle ID）、插件注入（公共库 + .dylib/.deb）、
//  扩展组件策略、权限与瘦身选项，以及沙盒专属默认项。
//

import Foundation

public enum PreInstallExtensionMode: Equatable {
    case automatic
    case keepAllCompatible
    case removeAll
    case custom(Set<String>)

    public var displayTitle: String {
        switch self {
        case .automatic:
            return "安装时默认处理"
        case .keepAllCompatible:
            return "保留全部兼容扩展"
        case .removeAll:
            return "移除全部扩展"
        case .custom(let names):
            return "已选 \(names.count) 个扩展"
        }
    }
}

public enum PreInstallSandboxMode: String, CaseIterable, Identifiable, Equatable {
    case autoOverwrite = "overwrite"
    case independentClone = "clone"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .autoOverwrite: return "自动覆盖并保留数据"
        case .independentClone: return "独立分身安装"
        }
    }
}

public enum PreInstallSandboxLaunchMode: Int, CaseIterable, Identifiable, Equatable {
    case globalDefault = -1
    case classic = 0
    case multitask = 1

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .globalDefault: return "跟随全局设置"
        case .classic: return "经典单开"
        case .multitask: return "多任务窗口"
        }
    }
}

public struct PreInstallSettings: Equatable {
    // 1. 外观与标识
    public var customDisplayName: String? = nil
    public var customIconPNGData: Data? = nil
    public var customBundleID: String? = nil
    public var customVersion: String? = nil

    // 2. 安装包增强
    public var enableFileSharing: Bool = false
    public var removeDeviceRestrictions: Bool = false
    public var minimumOSVersionOverride: String? = nil
    public var removeWatchApp: Bool = false

    // 3. 插件注入
    public var selectedSharedTweakFileNames: Set<String> = []
    public var importedTweakFileURLs: [URL] = []

    // 4. 扩展与导出（主屏幕签名通道）
    public var extensionMode: PreInstallExtensionMode = .automatic
    public var exportOnlyWithoutInstall: Bool = false

    // 5. 沙盒专属选项
    public var sandboxMode: PreInstallSandboxMode = .autoOverwrite
    public var sandboxLaunchMode: PreInstallSandboxLaunchMode = .globalDefault
    public var sandboxEnableJIT: Bool = false
    public var sandboxStripPlugIns: Bool = false

    public init() {}

    public var trimmedBundleID: String? {
        let s = customBundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return s.isEmpty ? nil : s
    }

    public var trimmedVersion: String? {
        let s = customVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return s.isEmpty ? nil : s
    }

    public var trimmedMinimumOSVersion: String? {
        let s = minimumOSVersionOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return s.isEmpty ? nil : s
    }

    public var trimmedDisplayName: String? {
        let s = customDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return s.isEmpty ? nil : s
    }

    /// 是否存在需要对 .app 包内容（图标 / Info.plist / dylib / Watch）进行改写的配置
    public var hasBundleMutations: Bool {
        customIconPNGData != nil
            || trimmedVersion != nil
            || enableFileSharing
            || removeDeviceRestrictions
            || trimmedMinimumOSVersion != nil
            || removeWatchApp
            || !selectedSharedTweakFileNames.isEmpty
            || !importedTweakFileURLs.isEmpty
    }

    /// 是否存在任意非默认配置
    public var hasCustomizations: Bool {
        hasBundleMutations
            || trimmedDisplayName != nil
            || trimmedBundleID != nil
            || extensionMode != .automatic
            || exportOnlyWithoutInstall
            || sandboxMode != .autoOverwrite
            || sandboxLaunchMode != .globalDefault
            || sandboxEnableJIT
            || sandboxStripPlugIns
    }

    /// 主弹窗「安装设置」入口展示的简短摘要徽章
    public func summaryBadges(for isAdHocDirectSignMode: Bool = false) -> [String] {
        var badges: [String] = []
        if customIconPNGData != nil { badges.append("改图标") }
        if trimmedDisplayName != nil { badges.append("改名") }
        if trimmedBundleID != nil { badges.append("改ID") }
        if trimmedVersion != nil { badges.append("改版本") }
        let tweakTotal = selectedSharedTweakFileNames.count + importedTweakFileURLs.count
        if tweakTotal > 0 { badges.append("插件 \(tweakTotal)") }
        switch extensionMode {
        case .automatic: break
        case .keepAllCompatible: badges.append("保留扩展")
        case .removeAll: badges.append("去扩展")
        case .custom(let set): badges.append("扩展 \(set.count)")
        }
        if enableFileSharing { badges.append("文件共享") }
        if removeDeviceRestrictions { badges.append("去机型限制") }
        if trimmedMinimumOSVersion != nil { badges.append("改最低系统") }
        if removeWatchApp { badges.append("去Watch") }
        if exportOnlyWithoutInstall { badges.append("仅导出") }
        if !isAdHocDirectSignMode {
            if sandboxMode == .independentClone { badges.append("分身") }
            if sandboxLaunchMode != .globalDefault { badges.append(sandboxLaunchMode.title) }
            if sandboxEnableJIT { badges.append("JIT") }
            if sandboxStripPlugIns { badges.append("精简扩展") }
        }
        return badges
    }

    /// 清理从文件导入时拷贝到临时目录的 .dylib / .deb 文件
    public func cleanupStagedTweaks() {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("PreInstallTweaks", isDirectory: true).standardized.path
        var dirsToRemove = Set<URL>()
        for url in importedTweakFileURLs {
            let stdPath = url.standardized.path
            if stdPath.hasPrefix(tempRoot) {
                try? fm.removeItem(at: url)
                let parent = url.deletingLastPathComponent()
                if parent.standardized.path != tempRoot {
                    dirsToRemove.insert(parent)
                }
            }
        }
        for dir in dirsToRemove {
            if ((try? fm.contentsOfDirectory(atPath: dir.path))?.isEmpty ?? false) {
                try? fm.removeItem(at: dir)
            }
        }
    }
}
