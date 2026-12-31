import Foundation
import UIKit
import ZIPFoundation
import CommonCrypto
import GnoixPluginKit

/// IPA 文件解包与元数据解析服务
public final class IPAParserService {
    public static let shared = IPAParserService()
    
    public struct IPAMetadata {
        public let appName: String
        public let bundleID: String
        public let version: String
        public let iconImage: UIImage?
        public let payloadAppPath: URL
    }
    
    private init() {}
    
    /// 容错解压整个 IPA 压缩包到目标目录。
    /// 部分第三方重打包工具（如飞网/爱思助手类）会把 `Payload/` 等目录条目写成普通文件属性（0100755 而非 040755），
    /// ZIPFoundation 会将其判定为 .file，先落成 0 字节文件，随后嵌套条目创建目录时报
    /// “无法将文件“Payload”保存在文件夹“official_sign_xxx”中，因为已存在同名文件”。
    /// 这里统一把以 `/` 结尾或类型为目录的条目按目录处理，并对目标路径做存在性清理与词法越界校验。
    public static func extractIPAArchive(_ archive: Archive, to destinationDir: URL, logPrefix: String = "[IPAParser]") {
        let fm = FileManager.default
        let rootLexPath = destinationDir.standardized.path
        for entry in archive {
            var rawPath = entry.path.replacingOccurrences(of: "\\", with: "/")
            while rawPath.hasPrefix("./") {
                rawPath = String(rawPath.dropFirst(2))
            }
            while rawPath.hasPrefix("/") {
                rawPath = String(rawPath.dropFirst())
            }
            if rawPath.isEmpty || rawPath.hasPrefix("__MACOSX/") || rawPath.contains("/__MACOSX/") {
                continue
            }
            let components = rawPath.split(separator: "/")
            if components.isEmpty || components.contains("..") {
                continue
            }
            let destinationURL = destinationDir.appendingPathComponent(rawPath)
            let destLexPath = destinationURL.standardized.path
            guard destLexPath == rootLexPath || destLexPath.hasPrefix(rootLexPath + "/") else {
                continue
            }
            let isDirectoryEntry = entry.type == .directory || rawPath.hasSuffix("/")
            if isDirectoryEntry {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: destinationURL.path, isDirectory: &isDir), !isDir.boolValue {
                    try? fm.removeItem(at: destinationURL)
                }
                try? fm.createDirectory(at: destinationURL, withIntermediateDirectories: true)
                continue
            }
            try? fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destinationURL.path) {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: destinationURL.path, isDirectory: &isDir), isDir.boolValue {
                    // 目录与文件条目同名冲突时优先保留目录内容，跳过该异常文件条目
                    continue
                }
                try? fm.removeItem(at: destinationURL)
            }
            do {
                _ = try archive.extract(entry, to: destinationURL, skipCRC32: true, allowUncontainedSymlinks: true)
            } catch {
                NSLog("%@ 解压条目 %@ 警告: %@ (已容错继续)", logPrefix, rawPath, error.localizedDescription)
            }
        }
    }
    
    /// 从外部导入的 IPA 快速解析元数据（仅按需提取 Info.plist 与图标，毫秒级响应）
    public func inspectIPA(at ipaURL: URL) throws -> IPAMetadata {
        let fileManager = FileManager.default
        let tempExtractDir = fileManager.temporaryDirectory.appendingPathComponent("inspect_\(UUID().uuidString)")
        try fileManager.createDirectory(at: tempExtractDir, withIntermediateDirectories: true, attributes: nil)
        defer {
            try? fileManager.removeItem(at: tempExtractDir)
        }
        
        // 1. 打开 IPA 压缩包 (ZIP 格式)
        guard fileManager.fileExists(atPath: ipaURL.path) else {
            throw NSError(domain: "IPAParserError", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法打开 IPA 文件：安装包不存在或临时文件已被清理，请重新选择安装包"])
        }
        guard let archive = Archive(url: ipaURL, accessMode: .read) else {
            throw NSError(domain: "IPAParserError", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法打开 IPA 文件：不是有效的 ZIP 压缩包"])
        }
        
        // 2. 寻找主程序 Info.plist 条目 (通常为 Payload/<AppName>.app/Info.plist)
        var plistEntry: Entry? = nil
        for entry in archive {
            let pathComponents = entry.path.split(separator: "/")
            if pathComponents.count == 3 && pathComponents[0] == "Payload" && pathComponents[1].hasSuffix(".app") && pathComponents[2] == "Info.plist" {
                plistEntry = entry
                break
            }
        }
        
        // 容错备选匹配
        if plistEntry == nil {
            for entry in archive {
                if entry.path.hasPrefix("Payload/") && entry.path.hasSuffix(".app/Info.plist") {
                    plistEntry = entry
                    break
                }
            }
        }
        
        guard let targetPlistEntry = plistEntry else {
            throw NSError(domain: "IPAParserError", code: 2, userInfo: [NSLocalizedDescriptionKey: "IPA 内部未找到有效的 Info.plist 应用程序配置"])
        }
        
        let destinationURL = tempExtractDir.appendingPathComponent("Info.plist")
        _ = try archive.extract(targetPlistEntry, to: destinationURL)
        
        guard let plistData = try? Data(contentsOf: destinationURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
            throw NSError(domain: "IPAParserError", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法解析该应用的 Info.plist"])
        }
        
        let appName = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? (ipaURL.deletingPathExtension().lastPathComponent)
        
        let bundleID = plist["CFBundleIdentifier"] as? String ?? "com.unknown.app"
        let version = plist["CFBundleShortVersionString"] as? String ?? (plist["CFBundleVersion"] as? String ?? "1.0")
        
        // 3. 按声明优先级解析图标。只读取主 .app 根目录，绝不从 PlugIns / Frameworks
        // 里按“包含 icon”模糊匹配，否则会把扩展或依赖库的图标误当作主应用图标。
        let appPrefix = Self.mainAppPrefix(for: targetPlistEntry.path)
        let declaredFileNames = Self.iconFileNames(from: plist)
        let declaredAssetNames = Self.iconAssetNames(from: plist)
        let defaultIconNames = ["AppIcon", "AppIcon60x60", "AppIcon76x76", "AppIcon83.5x83.5"]
        let assetNames = declaredAssetNames + declaredFileNames + defaultIconNames
        var icon: UIImage? = Self.extractDeclaredIcon(
            archive: archive,
            appPrefix: appPrefix,
            names: declaredFileNames + declaredAssetNames + defaultIconNames
        )
        // 现代 IPA 常把图标只编译进 Assets.car，磁盘上没有独立 PNG。
        if icon == nil {
            icon = Self.extractAssetCatalogIcon(
                archive: archive,
                appPrefix: appPrefix,
                plistEntry: targetPlistEntry,
                assetNames: assetNames,
                tempDirectory: tempExtractDir,
                fileManager: fileManager
            )
        }
        if icon == nil {
            icon = Self.extractRootArtwork(archive: archive)
        }
        if icon == nil {
            icon = Self.extractRootIconFallback(archive: archive, appPrefix: appPrefix)
        }
        
        return IPAMetadata(
            appName: appName,
            bundleID: bundleID,
            version: version,
            iconImage: icon,
            payloadAppPath: destinationURL.deletingLastPathComponent()
        )
    }
    
    /// 从未签名的 .ipa 文件按需提取主程序原生的 App Group 权限列表（仅流式读取 Info.plist / embedded.mobileprovision / 主可执行文件，不解压整个压缩包）
    public func extractAppGroups(fromIPA ipaURL: URL) -> [String] {
        guard let archive = Archive(url: ipaURL, accessMode: .read) else { return [] }
        
        var plistEntry: Entry?
        var appPrefix = ""
        for entry in archive {
            let parts = entry.path.split(separator: "/")
            if parts.count == 3 && parts[0] == "Payload" && parts[1].hasSuffix(".app") && parts[2] == "Info.plist" {
                plistEntry = entry
                appPrefix = "\(parts[0])/\(parts[1])/"
                break
            }
        }
        guard let infoEntry = plistEntry else { return [] }
        
        var infoData = Data()
        _ = try? archive.extract(infoEntry, bufferSize: 64 * 1024) { chunk in
            infoData.append(chunk)
        }
        guard let plist = (try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)) as? [String: Any] else {
            return []
        }
        
        var groups: [String] = []
        
        // 1. 优先尝试从原包 embedded.mobileprovision 读取声明的应用组
        if let provEntry = archive["\(appPrefix)embedded.mobileprovision"] {
            var provData = Data()
            _ = try? archive.extract(provEntry, bufferSize: 64 * 1024) { chunk in
                provData.append(chunk)
            }
            if let profile = ALTProvisioningProfile(data: provData),
               let provGroups = profile.entitlements[.appGroups] as? [String] {
                groups.append(contentsOf: provGroups)
            }
        }
        
        // 2. 从主二进制 Mach-O 内嵌签名 entitlements 读取应用组
        if let execName = plist["CFBundleExecutable"] as? String, !execName.isEmpty,
           let execEntry = archive["\(appPrefix)\(execName)"] {
            var execData = Data()
            _ = try? archive.extract(execEntry, bufferSize: 256 * 1024) { chunk in
                execData.append(chunk)
            }
            groups.append(contentsOf: Self.extractAppGroupsFromExecutableData(execData))
        }
        
        var seen = Set<String>()
        return groups
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    
    /// 从已解包的 .app 目录提取主程序原生的 App Group 权限列表
    public static func extractAppGroups(fromAppBundle appURL: URL) -> [String] {
        var groups: [String] = []
        let provURL = appURL.appendingPathComponent("embedded.mobileprovision")
        if let provData = try? Data(contentsOf: provURL),
           let profile = ALTProvisioningProfile(data: provData),
           let provGroups = profile.entitlements[.appGroups] as? [String] {
            groups.append(contentsOf: provGroups)
        }
        
        let infoURL = appURL.appendingPathComponent("Info.plist")
        if let infoData = try? Data(contentsOf: infoURL),
           let plist = (try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)) as? [String: Any],
           let execName = plist["CFBundleExecutable"] as? String, !execName.isEmpty {
            let execURL = appURL.appendingPathComponent(execName)
            if let execData = try? Data(contentsOf: execURL, options: [.mappedIfSafe]) {
                groups.append(contentsOf: extractAppGroupsFromExecutableData(execData))
            }
        }
        
        var seen = Set<String>()
        return groups
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    
    /// 快速扫描 Mach-O 二进制内嵌的 entitlements XML 段，提取 com.apple.security.application-groups 列表
    public static func extractAppGroupsFromExecutableData(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        let keyNeedle = Data("<key>com.apple.security.application-groups</key>".utf8)
        let plistOpenNeedle = Data("<plist".utf8)
        let plistCloseNeedle = Data("</plist>".utf8)
        
        var collected: [String] = []
        var searchStart = data.startIndex
        let maxWindow = 32 * 1024
        
        while searchStart < data.endIndex,
              let keyRange = data.range(of: keyNeedle, options: [], in: searchStart..<data.endIndex) {
            let backStart = data.index(keyRange.lowerBound, offsetBy: -min(maxWindow, data.distance(from: data.startIndex, to: keyRange.lowerBound)))
            let forwardEnd = data.index(keyRange.upperBound, offsetBy: min(maxWindow, data.distance(from: keyRange.upperBound, to: data.endIndex)))
            
            if let openRange = data.range(of: plistOpenNeedle, options: [.backwards], in: backStart..<keyRange.lowerBound),
               let closeRange = data.range(of: plistCloseNeedle, options: [], in: keyRange.upperBound..<forwardEnd) {
                let slice = Data(data[openRange.lowerBound..<closeRange.upperBound])
                if let entDict = (try? PropertyListSerialization.propertyList(from: slice, options: [], format: nil)) as? [String: Any],
                   let arr = entDict["com.apple.security.application-groups"] as? [String] {
                    collected.append(contentsOf: arr)
                }
            }
            searchStart = keyRange.upperBound
        }
        
        var seen = Set<String>()
        return collected
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    
    /// P1-A: 提取原应用的完整 entitlements 字典（键为 entitlements key 原始字符串），供签发后差异比对。
    /// 来源取并集：主程序 Mach-O 内嵌签名 entitlements（应用声明申请的）+ 内嵌 embedded.mobileprovision
    /// 的 entitlements（应用实际被授予的，同键以后者为准）。未签名/无 entitlements 时返回空字典。
    public func extractEntitlements(fromIPA ipaURL: URL) -> [String: Any] {
        guard let archive = Archive(url: ipaURL, accessMode: .read) else { return [:] }
        
        var plistEntry: Entry?
        var appPrefix = ""
        for entry in archive {
            let parts = entry.path.split(separator: "/")
            if parts.count == 3 && parts[0] == "Payload" && parts[1].hasSuffix(".app") && parts[2] == "Info.plist" {
                plistEntry = entry
                appPrefix = "\(parts[0])/\(parts[1])/"
                break
            }
        }
        guard let infoEntry = plistEntry else { return [:] }
        
        var infoData = Data()
        _ = try? archive.extract(infoEntry, bufferSize: 64 * 1024) { chunk in
            infoData.append(chunk)
        }
        guard let plist = (try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)) as? [String: Any] else {
            return [:]
        }
        
        var result: [String: Any] = [:]
        
        // 1. 主二进制 Mach-O 内嵌签名 entitlements（声明集）：
        // 采用流式滑动窗口扫描（峰值内存 ~320 KiB），避免将 150–400 MB 大型主二进制整文件读入内存导致真机 Jetsam OOM。
        if let execName = plist["CFBundleExecutable"] as? String, !execName.isEmpty,
           let execEntry = archive["\(appPrefix)\(execName)"] {
            let keyNeedle = Data("<key>application-identifier</key>".utf8)
            let plistCloseNeedle = Data("</plist>".utf8)
            let maxCarry = 64 * 1024
            var rollingWindow = Data()
            rollingWindow.reserveCapacity(320 * 1024)
            var foundEntitlements: [String: Any]?
            _ = try? archive.extract(execEntry, bufferSize: 256 * 1024) { chunk in
                if foundEntitlements != nil { return }
                rollingWindow.append(chunk)
                if rollingWindow.range(of: keyNeedle) != nil,
                   rollingWindow.range(of: plistCloseNeedle) != nil {
                    let parsed = Self.extractEntitlementsFromExecutableData(rollingWindow)
                    if !parsed.isEmpty {
                        foundEntitlements = parsed
                        rollingWindow.removeAll(keepingCapacity: false)
                        return
                    }
                }
                if rollingWindow.count > maxCarry {
                    rollingWindow = Data(rollingWindow.suffix(maxCarry))
                }
            }
            if let foundEntitlements {
                for (key, value) in foundEntitlements {
                    result[key] = value
                }
            }
        }
        
        // 2. 内嵌 profile 的 entitlements（实际授予集）覆盖同键
        if let provEntry = archive["\(appPrefix)embedded.mobileprovision"] {
            var provData = Data()
            _ = try? archive.extract(provEntry, bufferSize: 64 * 1024) { chunk in
                provData.append(chunk)
            }
            if let profile = ALTProvisioningProfile(data: provData) {
                for (key, value) in profile.entitlements {
                    result[key.rawValue] = value
                }
            }
        }
        
        return result
    }
    
    /// 扫描 Mach-O 内嵌签名 entitlements XML 段，返回完整 entitlements 字典。
    /// 以 <key>application-identifier</key> 为锚点（所有已签名应用必有），解析其所在的 <plist>…</plist> 片段。
    public static func extractEntitlementsFromExecutableData(_ data: Data) -> [String: Any] {
        guard !data.isEmpty else { return [:] }
        let keyNeedle = Data("<key>application-identifier</key>".utf8)
        let plistOpenNeedle = Data("<plist".utf8)
        let plistCloseNeedle = Data("</plist>".utf8)
        
        var searchStart = data.startIndex
        let maxWindow = 32 * 1024
        
        while searchStart < data.endIndex,
              let keyRange = data.range(of: keyNeedle, options: [], in: searchStart..<data.endIndex) {
            let backStart = data.index(keyRange.lowerBound, offsetBy: -min(maxWindow, data.distance(from: data.startIndex, to: keyRange.lowerBound)))
            let forwardEnd = data.index(keyRange.upperBound, offsetBy: min(maxWindow, data.distance(from: keyRange.upperBound, to: data.endIndex)))
            
            if let openRange = data.range(of: plistOpenNeedle, options: [.backwards], in: backStart..<keyRange.lowerBound),
               let closeRange = data.range(of: plistCloseNeedle, options: [], in: keyRange.upperBound..<forwardEnd) {
                let slice = Data(data[openRange.lowerBound..<closeRange.upperBound])
                if let entDict = (try? PropertyListSerialization.propertyList(from: slice, options: [], format: nil)) as? [String: Any],
                   entDict["application-identifier"] != nil {
                    return entDict
                }
            }
            searchStart = keyRange.upperBound
        }
        return [:]
    }
    
    /// 将新的描述文件注入 IPA 并生成已重签名的 IPA 文件
    /// 毫秒级零解压扫描 IPA 内部包含的顶层 App Extension（Payload/*.app/PlugIns/*.appex 或 Extensions/*.appex）
    /// 扫描 IPA 内每个顶层 App Extension 的容器目录与 NSExtensionPointIdentifier，
    /// 用于区分可与宿主共用主描述文件的扩展与必须单独列出的不兼容扩展（VPN、Extensions 目录等）。
    public struct IPAExtensionInfo: Sendable {
        public let name: String
        public let container: String
        public let extensionPoint: String?
    }

    public func inspectExtensionDetailsInIPA(at url: URL) -> [IPAExtensionInfo] {
        guard let archive = Archive(url: url, accessMode: .read) else { return [] }
        var containers: [String: (container: String, point: String?)] = [:]
        for entry in archive {
            let parts = entry.path.split(separator: "/").map(String.init)
            guard parts.count >= 4,
                  parts[0] == "Payload",
                  parts[1].hasSuffix(".app"),
                  (parts[2] == "PlugIns" || parts[2] == "Extensions"),
                  parts[3].hasSuffix(".appex") else { continue }
            let extName = parts[3]
            if parts.count == 4 {
                if containers[extName] == nil {
                    containers[extName] = (parts[2], nil)
                }
            } else if parts.count == 5, parts[4] == "Info.plist" {
                var raw = Data()
                _ = try? archive.extract(entry, consumer: { chunk in raw.append(chunk) })
                var point: String? = nil
                if let plist = (try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil)) as? [String: Any],
                   let ext = plist["NSExtension"] as? [String: Any] {
                    point = ext["NSExtensionPointIdentifier"] as? String
                }
                let existingContainer = containers[extName]?.container ?? parts[2]
                containers[extName] = (existingContainer, point)
            }
        }
        return containers.keys.sorted().compactMap { name in
            guard let info = containers[name] else { return nil }
            return IPAExtensionInfo(name: name, container: info.container, extensionPoint: info.point)
        }
    }

    public func inspectExtensionsInIPA(at url: URL) -> [String] {
        guard let archive = Archive(url: url, accessMode: .read) else { return [] }
        var found: Set<String> = []
        for entry in archive {
            let parts = entry.path.split(separator: "/").map(String.init)
            // 形如 Payload/<App>.app/PlugIns/<Ext>.appex/...
            if parts.count >= 4,
               parts[0] == "Payload",
               parts[1].hasSuffix(".app"),
               (parts[2] == "PlugIns" || parts[2] == "Extensions"),
               parts[3].hasSuffix(".appex") {
                found.insert(parts[3])
            }
        }
        return found.sorted()
    }

    public func repackageWithNewProvision(
        ipaURL: URL,
        provisionData: Data,
        targetBundleID: String? = nil,
        targetAppName: String,
        keepExtensions: Bool = false,
        allowedExtensionNames: Set<String>? = nil,
        reuseHostExtensionProfiles: Bool = false,
        hostPluginsToEmbed: [(manifest: GnoixPluginManifest, directory: URL)] = [],
        hostExtensionsToEmbed: [URL] = [],
        installSettings: PreInstallSettings? = nil,
        sharedTweaksDir: URL? = nil,
        onExtensionsRemoved: (([(name: String, reason: String)]) -> Void)? = nil,
        progressHandler: ((String, Double) -> Void)? = nil
    ) throws -> URL {
        let fileManager = FileManager.default
        let tempExtractDir = fileManager.temporaryDirectory.appendingPathComponent("repack_\(UUID().uuidString)")
        try fileManager.createDirectory(at: tempExtractDir, withIntermediateDirectories: true, attributes: nil)
        defer {
            try? fileManager.removeItem(at: tempExtractDir)
        }
        
        // 1. 解压源 IPA
        progressHandler?("正在读取源 IPA 压缩包架构...", 0.15)
        usleep(60_000)
        guard let archive = Archive(url: ipaURL, accessMode: .read) else {
            throw NSError(domain: "IPAParserError", code: 10, userInfo: [NSLocalizedDescriptionKey: "无法读取源 IPA 压缩包"])
        }
        
        progressHandler?("正在解压 Payload 应用资源包...", 0.25)
        usleep(60_000)
        Self.extractIPAArchive(archive, to: tempExtractDir)
        
        // 2. 定位 Payload/*.app
        let payloadDir = tempExtractDir.appendingPathComponent("Payload")
        let appDirs = try fileManager.contentsOfDirectory(at: payloadDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { $0.pathExtension == "app" }
        guard let appURL = appDirs.first else {
            throw NSError(domain: "IPAParserError", code: 11, userInfo: [NSLocalizedDescriptionKey: "IPA 内部未找到有效的 .app 应用程序包"])
        }
        
        // 3. 校验并校准 Bundle Identifier (仅当显式指定且与原包不同时才进行修改，例如宿主软件更新覆盖安装；保留其他应用原生独立 Bundle ID)
        progressHandler?("校准应用配置与 Bundle Identifier...", 0.50)
        usleep(60_000)
        let effectiveBundleID: String?
        if let target = targetBundleID, !target.isEmpty {
            effectiveBundleID = target
            let infoPlistURL = appURL.appendingPathComponent("Info.plist")
            if let plistData = try? Data(contentsOf: infoPlistURL),
               var plist = try? PropertyListSerialization.propertyList(from: plistData, options: .mutableContainersAndLeaves, format: nil) as? [String: Any] {
                let oldBundleID = plist["CFBundleIdentifier"] as? String
                if oldBundleID != target {
                    plist["CFBundleIdentifier"] = target
                    if let updatedData = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                        try? updatedData.write(to: infoPlistURL)
                    }
                }
            }
        } else {
            effectiveBundleID = nil
        }
        
        // 3.5 宿主原位更新时，把持久化的可选扩展组件（例如 GnoixProxyTunnel.appex）重新写入新包 PlugIns
        if !hostExtensionsToEmbed.isEmpty {
            let plugInsDir = appURL.appendingPathComponent("PlugIns", isDirectory: true)
            try? fileManager.createDirectory(at: plugInsDir, withIntermediateDirectories: true)
            let mainIDForInjectedExt: String = {
                if let effectiveBundleID, !effectiveBundleID.isEmpty { return effectiveBundleID }
                if let d = try? Data(contentsOf: appURL.appendingPathComponent("Info.plist")),
                   let plist = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any],
                   let bid = plist["CFBundleIdentifier"] as? String, !bid.isEmpty { return bid }
                return "cn.oily.app"
            }()
            for sourceExt in hostExtensionsToEmbed where sourceExt.pathExtension.lowercased() == "appex" {
                let extName = sourceExt.lastPathComponent
                let dst = plugInsDir.appendingPathComponent(extName, isDirectory: true)
                if fileManager.fileExists(atPath: dst.path) {
                    try? fileManager.removeItem(at: dst)
                }
                do {
                    try fileManager.copyItem(at: sourceExt, to: dst)
                } catch {
                    NSLog("[IPAParser] ⚠️ 更新时复制可选扩展 %@ 失败: %@", extName, error.localizedDescription)
                    continue
                }
                let extPlistURL = dst.appendingPathComponent("Info.plist")
                if let d = try? Data(contentsOf: extPlistURL),
                   var plist = (try? PropertyListSerialization.propertyList(from: d, options: .mutableContainersAndLeaves, format: nil)) as? [String: Any] {
                    let rawSuffix = (plist["CFBundleIdentifier"] as? String)?.components(separatedBy: ".").last
                        ?? dst.deletingPathExtension().lastPathComponent
                    let cleanSuffix = rawSuffix.filter { $0.isLetter || $0.isNumber || $0 == "-" }
                    let suffix = cleanSuffix.isEmpty ? "ext" : cleanSuffix
                    plist["CFBundleIdentifier"] = "\(mainIDForInjectedExt).\(suffix)"
                    if let out = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                        try? out.write(to: extPlistURL)
                    }
                }
                try? fileManager.removeItem(at: dst.appendingPathComponent("_CodeSignature"))
                try? fileManager.removeItem(at: dst.appendingPathComponent("embedded.mobileprovision"))
                NSLog("[IPAParser] 🧩 已将持久化的可选扩展组件 %@ 重新注入新 IPA", extName)
            }
        }

        // 4. 清理旧签名文件夹、DRM 与单描述文件无法支持的扩展与手表组件
        progressHandler?("清理旧签名缓存与冗余扩展...", 0.60)
        usleep(40_000)
        let codeSignatureURL = appURL.appendingPathComponent("_CodeSignature")
        if fileManager.fileExists(atPath: codeSignatureURL.path) {
            try? fileManager.removeItem(at: codeSignatureURL)
        }
        let scInfoURL = appURL.appendingPathComponent("SC_Info")
        if fileManager.fileExists(atPath: scInfoURL.path) {
            try? fileManager.removeItem(at: scInfoURL)
        }
        let plugInsURL = appURL.appendingPathComponent("PlugIns")
        if fileManager.fileExists(atPath: plugInsURL.path) {
            if keepExtensions {
                // 保留扩展并同步更新各扩展的 Bundle ID；描述文件必须与扩展 App ID 匹配，
                // 不能把主应用单 ID 描述文件硬写进去（会导致 0x8008016 / 扩展签名无效）
                let mainBundleIDForExt = targetBundleID ?? (
                    (try? PropertyListSerialization.propertyList(
                        from: Data(contentsOf: appURL.appendingPathComponent("Info.plist")),
                        options: [], format: nil
                    ) as? [String: Any])?["CFBundleIdentifier"] as? String ?? "cn.oily.app"
                )
                let mainMeta = SigningEngine.parseProvisionMetadata(from: provisionData)
                let mainProfileTeam = mainMeta?.teamID ?? ""

                let extURLs = (try? fileManager.contentsOfDirectory(at: plugInsURL, includingPropertiesForKeys: nil, options: .skipsHiddenFiles))?
                    .filter { $0.pathExtension == "appex" } ?? []
                var removedExtensions: [(name: String, reason: String)] = []
                for extURL in extURLs {
                    if let allowedExtensionNames {
                        let extFileName = extURL.lastPathComponent
                        let extBaseName = extURL.deletingPathExtension().lastPathComponent
                        let isAllowed = allowedExtensionNames.contains {
                            $0.caseInsensitiveCompare(extFileName) == .orderedSame ||
                            $0.caseInsensitiveCompare(extBaseName) == .orderedSame
                        }
                        if !isAllowed {
                            try? fileManager.removeItem(at: extURL)
                            continue
                        }
                    }
                    let extPlistURL = extURL.appendingPathComponent("Info.plist")
                    var newExtBundleID: String?
                    if let d = try? Data(contentsOf: extPlistURL),
                       var extPlist = (try? PropertyListSerialization.propertyList(from: d, options: .mutableContainersAndLeaves, format: nil)) as? [String: Any] {
                        let rawSuffix = (extPlist["CFBundleIdentifier"] as? String)?.components(separatedBy: ".").last
                            ?? extURL.deletingPathExtension().lastPathComponent
                        let cleanSuffix = rawSuffix.filter { $0.isLetter || $0.isNumber || $0 == "-" }
                        let suffix = cleanSuffix.isEmpty ? "ext" : cleanSuffix
                        let candidateID = "\(mainBundleIDForExt).\(suffix)"
                        extPlist["CFBundleIdentifier"] = candidateID
                        newExtBundleID = candidateID
                        if let out = try? PropertyListSerialization.data(fromPropertyList: extPlist, format: .xml, options: 0) {
                            try? out.write(to: extPlistURL)
                        }
                    }

                    let candidateExtID = newExtBundleID ?? ""
                    let extProvURL = extURL.appendingPathComponent("embedded.mobileprovision")
                    let hostExtProvURL = reuseHostExtensionProfiles
                        ? Bundle.main.builtInPlugInsURL?.appendingPathComponent(extURL.lastPathComponent).appendingPathComponent("embedded.mobileprovision")
                        : nil

                    func isCompatibleExtProfile(_ meta: SigningEngine.ProvisionProfileMetadata?) -> Bool {
                        guard let meta else { return false }
                        if let exp = meta.expirationDate, exp <= Date() { return false }
                        let teamOK = mainProfileTeam.isEmpty || meta.teamID.isEmpty || meta.teamID == mainProfileTeam
                        let idOK = !candidateExtID.isEmpty && SigningEngine.provisionAppID(meta.bundleIDPattern, matches: candidateExtID)
                        return teamOK && idOK
                    }

                    let existingMeta = (try? Data(contentsOf: extProvURL)).flatMap { SigningEngine.parseProvisionMetadata(from: $0) }
                    let hostExtData = hostExtProvURL.flatMap { try? Data(contentsOf: $0) }
                    let hostExtMeta = hostExtData.flatMap { SigningEngine.parseProvisionMetadata(from: $0) }
                    let extBaseName = extURL.deletingPathExtension().lastPathComponent
                    let isProxyExt = extBaseName.caseInsensitiveCompare("GnoixProxyTunnel") == .orderedSame
                    let extPlistDict = (try? Data(contentsOf: extPlistURL)).flatMap {
                        try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil) as? [String: Any]
                    }
                    let extPointID = ((extPlistDict?["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String)?.lowercased() ?? ""
                    let lowerExtBase = extBaseName.lowercased()
                    let isVPNExt = isProxyExt
                        || lowerExtBase.contains("loopback")
                        || lowerExtBase.contains("tunnel")
                        || extPointID == "com.apple.networkextension.packet-tunnel"
                    let customProxyExtData = isProxyExt ? SigningEngine.shared.getCustomProxyExtensionProvisionData() : nil
                    let customProxyExtMeta = customProxyExtData.flatMap { SigningEngine.parseProvisionMetadata(from: $0) }
                    func isProxyCompatibleProfile(_ meta: SigningEngine.ProvisionProfileMetadata?) -> Bool {
                        guard let meta else { return false }
                        if let exp = meta.expirationDate, exp <= Date() { return false }
                        guard meta.hasVPN else { return false }
                        let teamOK = mainProfileTeam.isEmpty || meta.teamID.isEmpty || meta.teamID == mainProfileTeam
                        return teamOK
                    }
                    let isCustomProxyTeamOK: Bool = isProxyCompatibleProfile(customProxyExtMeta)

                    if let customProxyExtData, isCustomProxyTeamOK {
                        try? customProxyExtData.write(to: extProvURL)
                        if let explicitID = customProxyExtMeta?.bundleIDPattern,
                           !explicitID.isEmpty,
                           !explicitID.contains("*"),
                           let d = try? Data(contentsOf: extPlistURL),
                           var extPlist = (try? PropertyListSerialization.propertyList(from: d, options: .mutableContainersAndLeaves, format: nil)) as? [String: Any] {
                            extPlist["CFBundleIdentifier"] = explicitID
                            if let out = try? PropertyListSerialization.data(fromPropertyList: extPlist, format: .xml, options: 0) {
                                try? out.write(to: extPlistURL)
                            }
                        }
                        NSLog("[IPAParser] 扩展 %@ 已写入独立 VPN 扩展描述文件 (pattern=%@, vpn=%d)", extURL.lastPathComponent, customProxyExtMeta?.bundleIDPattern ?? "?", customProxyExtMeta?.hasVPN == true ? 1 : 0)
                    } else if isVPNExt, isProxyCompatibleProfile(existingMeta) {
                        NSLog("[IPAParser] 扩展 %@ 自带可用的 VPN 描述文件 (pattern=%@, vpn=1)，直接复用", extURL.lastPathComponent, existingMeta?.bundleIDPattern ?? "?")
                    } else if isCompatibleExtProfile(existingMeta), !isVPNExt {
                        NSLog("[IPAParser] 扩展 %@ 自带匹配描述文件 (pattern=%@)，直接复用", extURL.lastPathComponent, existingMeta?.bundleIDPattern ?? "?")
                    } else if isVPNExt, let hostExtData, isProxyCompatibleProfile(hostExtMeta) {
                        try? hostExtData.write(to: extProvURL)
                        NSLog("[IPAParser] 扩展 %@ 已从当前宿主继承含 VPN 权限的描述文件 (pattern=%@, vpn=1)", extURL.lastPathComponent, hostExtMeta?.bundleIDPattern ?? "?")
                    } else if let hostExtData, isCompatibleExtProfile(hostExtMeta), !isVPNExt {
                        try? hostExtData.write(to: extProvURL)
                        NSLog("[IPAParser] 扩展 %@ 已从当前宿主继承匹配描述文件 (pattern=%@)", extURL.lastPathComponent, hostExtMeta?.bundleIDPattern ?? "?")
                    } else if isVPNExt, !(mainMeta?.hasVPN == true) {
                        try? fileManager.removeItem(at: extURL)
                        removedExtensions.append((
                            name: extURL.lastPathComponent,
                            reason: "未找到包含 packet-tunnel-provider 权限的描述文件"
                        ))
                        continue
                    } else {
                        // 与主应用共用当前导入的描述文件直接交由 ZSign 签名保留（兼容单全权限描述文件与通配符描述文件）
                        try? provisionData.write(to: extProvURL)
                        NSLog("[IPAParser] 扩展 %@ 已写入主描述文件并交由 ZSign 签名保留 (pattern=%@, vpn=%d, extID=%@)", extURL.lastPathComponent, mainMeta?.bundleIDPattern ?? "?", mainMeta?.hasVPN == true ? 1 : 0, candidateExtID)
                    }
                }
                if !removedExtensions.isEmpty {
                    onExtensionsRemoved?(removedExtensions)
                    progressHandler?("已移除 \(removedExtensions.count) 个不兼容扩展组件", 0.66)
                }
            } else {
                try? fileManager.removeItem(at: plugInsURL)
            }
        }
        // Extensions/（如 Watch 扩展）无法与宿主共享主描述文件，统一移除并在安装弹窗单独提示
        let extensionsURL = appURL.appendingPathComponent("Extensions")
        if fileManager.fileExists(atPath: extensionsURL.path) {
            try? fileManager.removeItem(at: extensionsURL)
        }
        for watchDirName in ["Watch", "WatchKit", "com.apple.WatchPlaceholder"] {
            let watchURL = appURL.appendingPathComponent(watchDirName)
            if fileManager.fileExists(atPath: watchURL.path) {
                try? fileManager.removeItem(at: watchURL)
            }
        }

        // 4.5 分发证书宿主原位更新：自动把已安装插件源库内嵌进新 IPA，避免覆盖更新后插件消失
        if !hostPluginsToEmbed.isEmpty {
            progressHandler?("正在保留并内嵌已安装插件...", 0.66)
            do {
                let embeddedNames = try ModulePluginLoader.embedStagedPluginFrameworks(
                    stagedPlugins: hostPluginsToEmbed,
                    into: appURL
                )
                NSLog("[IPAParser] 🧩 宿主更新已自动内嵌 %d 个插件框架: %@", embeddedNames.count, embeddedNames.joined(separator: ", "))
            } catch {
                // 插件内嵌失败不应阻塞宿主更新；Documents/Plugins 源库保留，更新后仍可手动内嵌
                NSLog("[IPAParser] ⚠️ 宿主更新自动内嵌插件失败（插件源库仍保留待手动内嵌）: %@", error.localizedDescription)
            }
        }

        // 4.6 安装前自定义配置（图标 / 版本 / 文件共享 / 机型限制 / 最低系统版本 / Watch 瘦身 / dylib/deb 注入）
        if let settings = installSettings {
            if let rawName = settings.trimmedDisplayName {
                AppBundleDisplayName.applyOverride(rawName, toAppBundle: appURL, fileManager: fileManager)
            }
            let customLogs = AppBundleCustomizer.applyInfoPlistAndCleanup(settings, toAppBundle: appURL, fileManager: fileManager)
            for line in customLogs {
                progressHandler?(line, 0.67)
            }
            let tweakRes = AppBundleCustomizer.injectTweaksForSpringboard(
                settings,
                intoAppBundle: appURL,
                sharedTweaksDir: sharedTweaksDir,
                fileManager: fileManager
            )
            if !tweakRes.injected.isEmpty {
                progressHandler?("已注入 \(tweakRes.injected.count) 个插件到 Frameworks", 0.675)
            }
            for warn in tweakRes.warnings {
                NSLog("[IPAParser] ⚠️ 插件注入提示: %@", warn)
            }
        }

        if let enumerator = fileManager.enumerator(at: appURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            var oldSigs: [URL] = []
            for case let itemURL as URL in enumerator {
                if itemURL.lastPathComponent == "_CodeSignature" {
                    oldSigs.append(itemURL)
                }
            }
            for sig in oldSigs {
                try? fileManager.removeItem(at: sig)
            }
        }
        
        // 5. 写入目标 embedded.mobileprovision
        progressHandler?("注入 1 年独立描述文件 embedded.mobileprovision...", 0.68)
        usleep(40_000)
        let provisionURL = appURL.appendingPathComponent("embedded.mobileprovision")
        try provisionData.write(to: provisionURL)
        
        // 6. 核心：调用原生 Mach-O 签名引擎 ZSign 对 .app 目录与 Frameworks 进行真实签名与 CodeResources 构建
        progressHandler?("端内原生 Mach-O 签名中 (写入 LC_CODE_SIGNATURE 与动态库)...", 0.75)
        guard let creds = SigningEngine.shared.getActiveCustomSigningCredentials() else {
            throw NSError(domain: "SigningEngineError", code: 12, userInfo: [NSLocalizedDescriptionKey: "未找到有效的 1 年证书 P12 私钥文件，无法完成 Mach-O 代码签名"])
        }
        
        do {
            try ZSignBridge.signAppFolder(
                appURL.path,
                p12Path: creds.p12Path,
                password: creds.password,
                provisionPath: creds.provisionPath,
                bundleId: effectiveBundleID
            )
        } catch {
            throw NSError(domain: "ZSignError", code: 13, userInfo: [NSLocalizedDescriptionKey: "原生 Mach-O 代码签名失败: \(error.localizedDescription)"])
        }
        
        // 8. 重新打包为输出 IPA
        progressHandler?("正在重新压缩并生成最终已签名 IPA...", 0.88)
        usleep(60_000)
        let outputDir = SigningEngine.shared.getOutputIPADirectory()
        let cleanName = targetAppName.replacingOccurrences(of: " ", with: "_")
        let outputIPAURL = outputDir.appendingPathComponent("\(cleanName)_signed.ipa")
        if fileManager.fileExists(atPath: outputIPAURL.path) {
            try? fileManager.removeItem(at: outputIPAURL)
        }
        
        try fileManager.zipItem(at: tempExtractDir, to: outputIPAURL, shouldKeepParent: false)
        progressHandler?("IPA 重新打包完成！1 年独立证书签名就绪！", 1.0)
        usleep(60_000)
        return outputIPAURL
    }
    
    /// 构建 iOS 系统标准的 CodeResources 资源哈希校验清单
    private func generateCodeResources(for appURL: URL, outputURL: URL) throws {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(at: appURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return
        }
        
        var filesDict: [String: Any] = [:]
        var files2Dict: [String: Any] = [:]
        let appPath = appURL.path
        
        let execName = (try? PropertyListSerialization.propertyList(from: Data(contentsOf: appURL.appendingPathComponent("Info.plist")), options: [], format: nil) as? [String: Any])?["CFBundleExecutable"] as? String ?? ""
        
        for case let fileURL as URL in enumerator {
            guard let isRegular = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile, isRegular == true else {
                continue
            }
            let subPath = String(fileURL.path.dropFirst(appPath.count + 1))
            if subPath.hasPrefix("_CodeSignature") || (!execName.isEmpty && subPath == execName) {
                continue
            }
            
            if let fileData = try? Data(contentsOf: fileURL) {
                var sha1 = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
                fileData.withUnsafeBytes { ptr in
                    _ = CC_SHA1(ptr.baseAddress, CC_LONG(fileData.count), &sha1)
                }
                var sha256 = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
                fileData.withUnsafeBytes { ptr in
                    _ = CC_SHA256(ptr.baseAddress, CC_LONG(fileData.count), &sha256)
                }
                
                let sha1Data = Data(sha1)
                let sha256Data = Data(sha256)
                
                filesDict[subPath] = sha1Data
                files2Dict[subPath] = [
                    "hash": sha1Data,
                    "hash2": sha256Data
                ]
            }
        }
        
        let codeResources: [String: Any] = [
            "files": filesDict,
            "files2": files2Dict,
            "rules": [
                "^.*": true,
                "^.*\\.lproj/": ["weight": 100],
                "^version\\.plist$": true
            ],
            "rules2": [
                "^.*": true,
                "^.*\\.lproj/": ["weight": 100],
                "^version\\.plist$": true
            ]
        ]
        
        let plistData = try PropertyListSerialization.data(fromPropertyList: codeResources, format: .xml, options: 0)
        try plistData.write(to: outputURL, options: .atomic)
    }
    
    /// 为 Bundle ID 生成确定性的短后缀 (FNV-1a 32bit → 8 位十六进制)。
    ///
    /// 用途：当第三方 IPA 的 Bundle ID 与宿主冲突、必须隔离重命名时，
    /// 后缀必须对同一个原始 ID 永远保持一致，否则每次重签都会在苹果开发者中心
    /// 新建一个 App ID，把每周 10 个免费配额全部烧光。
    public static func stableShortSuffix(for bundleID: String) -> String {
        let normalized = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var hash: UInt32 = 2_166_136_261
        for byte in normalized.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return String(format: "%08x", hash)
    }

    /// 权威规范化 Bundle Identifier：
    /// 1. 剔除头部可能附带的 10 位 Team ID 前缀 (例如 "836WW7U6VX.cn.oily.gnoix" -> "cn.oily.gnoix")
    /// 2. 剥离尾部所有的 Team ID / 随机后缀 (例如 "cn.oily.gnoix.836ww7u6vx" -> "cn.oily.gnoix")
    /// 3. 统一转换为全小写，确保与苹果开发者服务端的 RFC 1034 规范 100% 匹配
    public static func normalizeBundleIdentifier(_ bundleID: String, specificTeamID: String? = nil) -> String {
        var trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        
        // 剥离头部可能存在的 10 位 Team ID 前缀 (如 836WW7U6VX.cn.oily.Gnoix)
        if let team = specificTeamID?.trimmingCharacters(in: .whitespacesAndNewlines), !team.isEmpty {
            let prefixWithDot = "\(team)."
            if trimmed.lowercased().hasPrefix(prefixWithDot.lowercased()) {
                trimmed = String(trimmed.dropFirst(prefixWithDot.count))
            }
        }
        let parts = trimmed.components(separatedBy: ".")
        if parts.count > 2 && parts[0].count == 10 && parts[0].allSatisfy({ $0.isLetter || $0.isNumber }) {
            trimmed = parts.dropFirst().joined(separator: ".")
        }
        
        // 剥离尾部 Team ID 后缀
        trimmed = stripAllTeamIDSuffixes(from: trimmed, specificTeamID: specificTeamID)
        return trimmed.lowercased()
    }
    
    /// 判断指定 Bundle ID 是否为多任务子进程扩展（Gnoix Process `.gnoixprocess` 或 LiveProcess `.liveprocess`）
    public static func isMultitaskProcessExtension(
        _ bundleID: String,
        specificTeamID: String? = nil
    ) -> Bool {
        let lower = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let stripped = stripAllTeamIDSuffixes(from: lower, specificTeamID: specificTeamID).lowercased()
        let suffixes = [".gnoixprocess", ".liveprocess"]
        for suffix in suffixes {
            if lower.hasSuffix(suffix) || lower.contains("\(suffix).") || stripped.hasSuffix(suffix) {
                return true
            }
        }
        if lower.contains("gnoixprocess") || lower.contains("liveprocess") {
            return true
        }
        return false
    }

    /// 从多任务子扩展 Bundle ID（如 com.kdt.livecontainer.liveprocess.XXXXXXXXXX 或 com.kdt.livecontainer.XXXXXXXXXX.liveprocess）
    /// 彻底剥离扩展名及 Team ID，还原出父级主应用的纯净根标识符（例如 com.kdt.livecontainer）
    public static func parentBaseID(
        forExtensionBundleID bundleID: String,
        specificTeamID: String? = nil
    ) -> String {
        var clean = stripAllTeamIDSuffixes(from: bundleID, specificTeamID: specificTeamID).lowercased()
        if clean.hasSuffix(".liveprocess") {
            clean = String(clean.dropLast(".liveprocess".count))
        } else if clean.hasSuffix(".gnoixprocess") {
            clean = String(clean.dropLast(".gnoixprocess".count))
        } else {
            var parts = clean.components(separatedBy: ".")
            if let idx = parts.lastIndex(where: { $0 == "liveprocess" || $0 == "gnoixprocess" }) {
                parts = Array(parts.prefix(idx))
                clean = parts.joined(separator: ".")
            } else if parts.count > 1 {
                parts.removeLast()
                clean = parts.joined(separator: ".")
            }
        }
        clean = stripAllTeamIDSuffixes(from: clean, specificTeamID: specificTeamID).lowercased()
        return clean
    }

    /// 智能识别目标 Bundle ID / 应用名是否为宿主应用《Gnoix》
    /// 无论用户在 Xcode 中如何自定义宿主后缀（如 .admin, .VX8N6X9T3K, .dev, .beta），只要属于宿主同源即判定为宿主
    public static func isHostApplication(
        bundleID: String,
        appName: String? = nil,
        specificTeamID: String? = nil
    ) -> Bool {
        let hostRealID = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        
        // 0. 任何 App Extension（如 .gnoixprocess / .liveprocess / .share / .shareextension 等）属于独立扩展，绝不能被误判为宿主 .app 本体
        if isMultitaskProcessExtension(bundleID, specificTeamID: specificTeamID) {
            return false
        }
        let lowerBundleForExtCheck = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerBundleForExtCheck.hasSuffix(".share")
            || lowerBundleForExtCheck.hasSuffix(".shareextension")
            || lowerBundleForExtCheck.contains(".share.")
            || lowerBundleForExtCheck.contains("shareextension") {
            return false
        }

        // 1. 精确匹配当前运行宿主的 Bundle ID
        if bundleID.caseInsensitiveCompare(hostRealID) == .orderedSame {
            return true
        }
        
        // 2. 剥除 Team ID 后完全一致
        let cleanHost = stripAllTeamIDSuffixes(from: hostRealID, specificTeamID: specificTeamID).lowercased()
        let cleanInput = stripAllTeamIDSuffixes(from: bundleID, specificTeamID: specificTeamID).lowercased()
        if cleanInput == cleanHost {
            return true
        }
        
        // 3. 应用名称为 Gnoix（不区分大小写）
        if let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), name == "gnoix" {
            return true
        }
        
        // 4. 输入包与宿主均属于 Gnoix 根前缀 (如 cn.oily.gnoix 与 cn.oily.gnoix.admin)
        let isInputGnoixRoot = cleanInput == "cn.oily.gnoix" || cleanInput.hasPrefix("cn.oily.gnoix.")
        let isHostGnoixRoot = cleanHost == "cn.oily.gnoix" || cleanHost.hasPrefix("cn.oily.gnoix.")
        if isInputGnoixRoot && isHostGnoixRoot {
            return true
        }
        
        // 5. 宿主带自定义后缀 (如 cn.oily.gnoix.admin)，而传入的是官方标准根 ID (cn.oily.gnoix)
        if cleanHost.hasPrefix(cleanInput + ".") || cleanInput.hasPrefix(cleanHost + ".") {
            return true
        }
        
        return false
    }

    /// 彻底剥离 Bundle ID 末尾的所有 Team ID 后缀，还原出最纯粹的根 Bundle ID
    /// 例如：
    /// - "com.kdt.livecontainer.VX8N6X9T3K.VX8N6X9T3K" -> "com.kdt.livecontainer"
    /// - "com.kdt.livecontainer.ABCDE12345" -> "com.kdt.livecontainer"
    /// - "cn.oily.Gnoix" -> "cn.oily.Gnoix"
    public static func stripAllTeamIDSuffixes(from bundleID: String, specificTeamID: String? = nil) -> String {
        var trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        
        let specificLower = specificTeamID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        
        var changed = true
        while changed {
            changed = false
            let parts = trimmed.components(separatedBy: ".")
            guard parts.count > 2 else { break }
            
            let lastPart = parts[parts.count - 1]
            let lastLower = lastPart.lowercased()
            
            // 1. 匹配已知指定的当前登录 Team ID
            if let spec = specificLower, !spec.isEmpty, spec != "未知", lastLower == spec {
                trimmed = parts.dropLast().joined(separator: ".")
                changed = true
                continue
            }
            
            // 2. 匹配相邻完全相同的重复段 (如 .TEAMID.TEAMID)
            if parts.count >= 4 && lastLower == parts[parts.count - 2].lowercased() {
                trimmed = parts.dropLast().joined(separator: ".")
                changed = true
                continue
            }
            
            // 3. 匹配内嵌在 App Extension 子扩展倒数第二段的 Team ID (如 host.TEAMID.extension -> host.extension)
            if parts.count >= 3 {
                let secondToLast = parts[parts.count - 2].lowercased()
                let isMatchSpec = specificLower != nil && !specificLower!.isEmpty && specificLower != "未知" && secondToLast == specificLower!
                let isTenCharTeamID = parts[parts.count - 2].count == 10 &&
                    parts[parts.count - 2].allSatisfy { $0.isLetter || $0.isNumber } &&
                    parts[parts.count - 2].contains { $0.isNumber } &&
                    parts[parts.count - 2].contains { $0.isLetter }
                if isMatchSpec || isTenCharTeamID {
                    var newParts = parts
                    newParts.remove(at: parts.count - 2)
                    trimmed = newParts.joined(separator: ".")
                    changed = true
                    continue
                }
            }
            
            // 4. 匹配苹果官方标准的 10 位混合 Team ID (如 VX8N6X9T3K)
            // 苹果开发者 Team ID 规则：长度恰好 10 字符，由大写字母与数字组成
            if lastPart.count == 10 {
                let isAlphanumeric = lastPart.allSatisfy { $0.isLetter || $0.isNumber }
                let hasDigit = lastPart.contains { $0.isNumber }
                let hasLetter = lastPart.contains { $0.isLetter }
                if isAlphanumeric && hasDigit && hasLetter {
                    trimmed = parts.dropLast().joined(separator: ".")
                    changed = true
                    continue
                }
            }
        }
        
        return trimmed
    }

    /// 校验单个 Bundle ID 分段是否符合苹果 10 位混合字母数字 Team ID 格式
    private static func isTenCharAppleTeamIDSegment(_ segment: String) -> Bool {
        segment.count == 10
            && segment.allSatisfy { $0.isLetter || $0.isNumber }
            && segment.contains { $0.isNumber }
            && segment.contains { $0.isLetter }
    }

    /// 从 Bundle ID 提取苹果 10 位混合字母数字 Team ID（支持末尾 `.TEAMID` 以及扩展倒数第二段 `.TEAMID.ext`）
    public static func extractEmbeddedTeamID(from bundleID: String) -> String? {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.components(separatedBy: ".")
        if parts.count >= 3, let last = parts.last, isTenCharAppleTeamIDSegment(last) {
            return last.uppercased()
        }
        if parts.count >= 4 {
            let secondToLast = parts[parts.count - 2]
            if isTenCharAppleTeamIDSegment(secondToLast) {
                return secondToLast.uppercased()
            }
        }
        return nil
    }
    
    /// SideStore 官方标准：生成符合 Apple 规范的基础 Bundle ID
    /// 核心铁律：底层的 isideload / apple_codesign 会且仅会在 Mach-O 代码签名时，
    /// 自动读取 Info.plist 的 CFBundleIdentifier，并无条件追加单一的 .<teamID>。
    /// 因此传递给底层签名引擎的 Info.plist 中的 Bundle ID，必须是干干净净的基础根标识符 (例如 com.kdt.livecontainer)。
    /// 严禁在此处预先附加 .<teamID>，否则底层会再次追加导致出现双重 Team ID (.VX8N6X9T3K.VX8N6X9T3K)
    /// 并在苹果开发者中心注册重复的垃圾 App ID，极其严重地浪费每周仅有 10 个的珍贵配额！
    public static func sanitizeBundleID(
        originalID: String,
        appName: String,
        teamID: String? = nil,
        existingAppIDs: [String] = []
    ) -> String {
        let baseBundleID = stripAllTeamIDSuffixes(from: originalID, specificTeamID: teamID)
        NSLog("[IPAParser] 净化原始 Bundle ID: %@ -> 基础根标识符: %@ (供 isideload 追加唯一 .<TeamID>)", originalID, baseBundleID)
        return baseBundleID
    }
    
    /// 在代码签名之前对 IPA 进行净化和防冲突预处理：
    /// 1. 解构 Payload/*.app
    /// 2. 将 CFBundleIdentifier 重写为安全的团队唯一标识符，防止 Apple 报 9401 错误并复用配额
    /// 3. 按需移除或保留 PlugIns (App Extensions)：默认剥离以节省 App ID 槽位，
    ///    宿主/MultiTask 场景可保留，交给 isideload 为每个 appex 单独申请描述文件
    /// 4. 清理旧 _CodeSignature 与 embedded.mobileprovision
    /// 5. 重新组装为供 apple_codesign 签名的净版 IPA
    public func prepareIPAForSigning(
        ipaURL: URL,
        teamID: String? = nil,
        existingAppIDs: [String] = [],
        keepExtensions: Bool = false,
        allowedExtensionNames: Set<String>? = nil,
        displayNameOverride: String? = nil
    ) throws -> (sanitizedIPAURL: URL, bundleID: String, appName: String) {
        let fileManager = FileManager.default
        let tempExtractDir = fileManager.temporaryDirectory.appendingPathComponent("sanitize_\(UUID().uuidString)")
        try fileManager.createDirectory(at: tempExtractDir, withIntermediateDirectories: true, attributes: nil)
        defer {
            try? fileManager.removeItem(at: tempExtractDir)
        }
        
        // 1. 读取原 IPA 压缩包
        guard let archive = Archive(url: ipaURL, accessMode: .read) else {
            throw NSError(domain: "IPAParserError", code: 20, userInfo: [NSLocalizedDescriptionKey: "无法打开待签名 IPA 文件"])
        }
        
        Self.extractIPAArchive(archive, to: tempExtractDir)
        
        // 2. 定位 Payload/*.app
        let payloadDir = tempExtractDir.appendingPathComponent("Payload")
        let appDirs = (try? fileManager.contentsOfDirectory(at: payloadDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles))?
            .filter { $0.pathExtension == "app" } ?? []
        guard let appURL = appDirs.first else {
            throw NSError(domain: "IPAParserError", code: 21, userInfo: [NSLocalizedDescriptionKey: "IPA 内部未找到有效的 .app 应用程序包"])
        }
        
        // 3. 读取并修改 Info.plist
        let infoPlistURL = appURL.appendingPathComponent("Info.plist")
        guard let plistData = try? Data(contentsOf: infoPlistURL),
              var plist = (try? PropertyListSerialization.propertyList(from: plistData, options: .mutableContainersAndLeaves, format: nil)) as? [String: Any] else {
            throw NSError(domain: "IPAParserError", code: 22, userInfo: [NSLocalizedDescriptionKey: "无法解析应用 Info.plist 配置"])
        }
        
        let originalAppName = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? ipaURL.deletingPathExtension().lastPathComponent
        let cleanedDisplayName = displayNameOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let appName = cleanedDisplayName.isEmpty ? originalAppName : cleanedDisplayName
        
        let originalBundleID = plist["CFBundleIdentifier"] as? String ?? "com.unknown.app"
        let newBundleID = Self.sanitizeBundleID(
            originalID: originalBundleID,
            appName: appName,
            teamID: teamID,
            existingAppIDs: existingAppIDs
        )
        
        plist["CFBundleIdentifier"] = newBundleID
        if !cleanedDisplayName.isEmpty {
            plist["CFBundleDisplayName"] = cleanedDisplayName
            plist["CFBundleName"] = cleanedDisplayName
        }
        let updatedPlistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try updatedPlistData.write(to: infoPlistURL)
        if !cleanedDisplayName.isEmpty {
            // 主 plist 已写入，这里再同步各本地化 InfoPlist.strings，避免界面仍读到原名。
            AppBundleDisplayName.applyOverride(cleanedDisplayName, toAppBundle: appURL, fileManager: fileManager)
        }
        
        // 4. 清理旧签名与 PlugIns
        let codeSigURL = appURL.appendingPathComponent("_CodeSignature")
        if fileManager.fileExists(atPath: codeSigURL.path) {
            try? fileManager.removeItem(at: codeSigURL)
        }
        let plugInsURL = appURL.appendingPathComponent("PlugIns")
        if fileManager.fileExists(atPath: plugInsURL.path) {
            if keepExtensions {
                // isideload 会把每个 appex 重挂到 <appID>.<suffix> 并单独申请 7 天描述文件，
                // 因此保留扩展不会串用主应用描述文件
                if let allowedExtensionNames, !allowedExtensionNames.isEmpty {
                    let extItems = (try? fileManager.contentsOfDirectory(at: plugInsURL, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
                    for extURL in extItems where extURL.pathExtension == "appex" {
                        let fileName = extURL.lastPathComponent
                        let baseName = extURL.deletingPathExtension().lastPathComponent
                        let allowed = allowedExtensionNames.contains {
                            $0.caseInsensitiveCompare(fileName) == .orderedSame ||
                            $0.caseInsensitiveCompare(baseName) == .orderedSame
                        }
                        if !allowed {
                            try? fileManager.removeItem(at: extURL)
                        }
                    }
                }
                NSLog("[IPAParser] 已保留 PlugIns 扩展，交由 isideload 逐个扩展签名")
            } else {
                try? fileManager.removeItem(at: plugInsURL)
            }
        }
        let provURL = appURL.appendingPathComponent("embedded.mobileprovision")
        if fileManager.fileExists(atPath: provURL.path) {
            try? fileManager.removeItem(at: provURL)
        }
        
        // 5. 打包为净版输出 IPA
        let outputDir = fileManager.temporaryDirectory.appendingPathComponent("CleanIPAs", isDirectory: true)
        try? fileManager.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let sanitizedIPAURL = outputDir.appendingPathComponent("clean_\(UUID().uuidString).ipa")
        if fileManager.fileExists(atPath: sanitizedIPAURL.path) {
            try? fileManager.removeItem(at: sanitizedIPAURL)
        }
        
        try fileManager.zipItem(at: tempExtractDir, to: sanitizedIPAURL, shouldKeepParent: false)
        return (sanitizedIPAURL, newBundleID, appName)
    }

    // MARK: - IPA 图标解析（声明优先、主 Bundle 隔离、支持 Assets.car）

    private static func mainAppPrefix(for plistPath: String) -> String {
        let components = plistPath.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 2 else { return "" }
        return components.dropLast().joined(separator: "/") + "/"
    }

    private static func iconFileNames(from plist: [String: Any]) -> [String] {
        var names: [String] = []
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            guard let icons = plist[key] as? [String: Any],
                  let primary = icons["CFBundlePrimaryIcon"] as? [String: Any] else { continue }
            if let list = primary["CFBundleIconFiles"] as? [String] {
                names.append(contentsOf: list)
            } else if let one = primary["CFBundleIconFiles"] as? String {
                names.append(one)
            }
        }
        for key in ["CFBundleIconFiles", "CFBundleIconFiles~ipad"] {
            if let list = plist[key] as? [String] {
                names.append(contentsOf: list)
            } else if let one = plist[key] as? String {
                names.append(one)
            }
        }
        if let file = plist["CFBundleIconFile"] as? String {
            names.append(file)
        }
        return deduplicatedIconNames(names)
    }

    private static func iconAssetNames(from plist: [String: Any]) -> [String] {
        var names: [String] = []
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            guard let icons = plist[key] as? [String: Any],
                  let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
                  let name = primary["CFBundleIconName"] as? String else { continue }
            names.append(name)
        }
        return deduplicatedIconNames(names)
    }

    private static func deduplicatedIconNames(_ rawNames: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in rawNames {
            let name = (raw as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            result.append(name)
        }
        return result
    }

    private static func imageExtensionRank(_ path: String) -> Int? {
        switch (path as NSString).pathExtension.lowercased() {
        case "png": return 3
        case "jpg", "jpeg": return 2
        case "webp": return 1
        default: return nil
        }
    }

    private static func iconStem(_ path: String) -> String {
        let fileName = (path as NSString).lastPathComponent
        guard imageExtensionRank(fileName) != nil else { return fileName }
        return (fileName as NSString).deletingPathExtension
    }

    private static func iconScaleRank(_ path: String) -> Int {
        let stem = iconStem(path).lowercased()
        if stem.contains("@3x") { return 4 }
        if stem.contains("@2x") { return 3 }
        if stem.contains("@1x") { return 2 }
        return 1
    }

    /// 只返回目标 .app 根目录下的普通文件（排除子目录、扩展、框架与符号链接）。
    private static func mainAppRootEntries(archive: Archive, appPrefix: String) -> [Entry] {
        guard !appPrefix.isEmpty else { return [] }
        return archive.filter { entry in
            guard entry.type == .file, entry.path.hasPrefix(appPrefix) else { return false }
            let remainder = entry.path.dropFirst(appPrefix.count)
            return !remainder.isEmpty && !remainder.contains("/")
        }
    }

    private static func decodeIconEntry(_ entry: Entry, archive: Archive) -> UIImage? {
        // 防止异常压缩包把超大资源读入内存；真实 IPA 图标远小于该上限。
        guard entry.uncompressedSize > 0, entry.uncompressedSize <= 64 * 1024 * 1024 else { return nil }
        var data = Data()
        data.reserveCapacity(Int(min(entry.uncompressedSize, 1024 * 1024)))
        do {
            _ = try archive.extract(entry, bufferSize: 64 * 1024) { chunk in
                data.append(chunk)
            }
        } catch {
            return nil
        }
        guard !data.isEmpty, let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else {
            return nil
        }
        return image
    }

    private static func extractDeclaredIcon(
        archive: Archive,
        appPrefix: String,
        names: [String]
    ) -> UIImage? {
        let rootImages = mainAppRootEntries(archive: archive, appPrefix: appPrefix)
            .filter { imageExtensionRank($0.path) != nil }
        guard !rootImages.isEmpty else { return nil }

        var seenEntries = Set<String>()
        for rawName in names {
            let base = iconStem(rawName).lowercased()
            guard !base.isEmpty else { continue }
            let matches = rootImages.filter { entry in
                let stem = iconStem(entry.path).lowercased()
                return stem == base || stem.hasPrefix(base + "@") || stem.hasPrefix(base + "~")
            }.sorted { lhs, rhs in
                let lScale = iconScaleRank(lhs.path)
                let rScale = iconScaleRank(rhs.path)
                if lScale != rScale { return lScale > rScale }
                if lhs.uncompressedSize != rhs.uncompressedSize {
                    return lhs.uncompressedSize > rhs.uncompressedSize
                }
                return lhs.path < rhs.path
            }
            for entry in matches where seenEntries.insert(entry.path).inserted {
                if let image = decodeIconEntry(entry, archive: archive) {
                    return image
                }
            }
        }
        return nil
    }

    private static func extractAssetCatalogIcon(
        archive: Archive,
        appPrefix: String,
        plistEntry: Entry,
        assetNames: [String],
        tempDirectory: URL,
        fileManager: FileManager
    ) -> UIImage? {
        let rootEntries = mainAppRootEntries(archive: archive, appPrefix: appPrefix)
        guard let assetsEntry = rootEntries.first(where: {
            ($0.path as NSString).lastPathComponent.caseInsensitiveCompare("Assets.car") == .orderedSame
        }) else {
            return nil
        }
        let bundleURL = tempDirectory.appendingPathComponent("IconCatalog.app", isDirectory: true)
        try? fileManager.removeItem(at: bundleURL)
        do {
            try fileManager.createDirectory(at: bundleURL, withIntermediateDirectories: true)
            _ = try archive.extract(plistEntry, to: bundleURL.appendingPathComponent("Info.plist"))
            _ = try archive.extract(assetsEntry, to: bundleURL.appendingPathComponent("Assets.car"))
        } catch {
            return nil
        }
        guard let bundle = Bundle(url: bundleURL) else { return nil }
        for rawName in assetNames {
            let name = (rawName as NSString).lastPathComponent
            guard !name.isEmpty else { continue }
            if let image = UIImage(named: name, in: bundle, compatibleWith: nil),
               image.size.width > 0, image.size.height > 0 {
                return image
            }
        }
        return nil
    }

    private static func extractRootArtwork(archive: Archive) -> UIImage? {
        // iTunesArtwork / iTunesArtwork@2x 位于 IPA 压缩包根目录（与 Payload 同级），
        // 不在 Payload/*.app 内，因此这里不能复用 mainAppRootEntries。
        let artwork = archive.filter { entry in
            guard entry.type == .file, !entry.path.contains("/") else { return false }
            let stem = iconStem(entry.path).lowercased()
            return stem == "itunesartwork" || stem.hasPrefix("itunesartwork@")
        }.sorted { lhs, rhs in
            let lScale = iconScaleRank(lhs.path)
            let rScale = iconScaleRank(rhs.path)
            if lScale != rScale { return lScale > rScale }
            return lhs.uncompressedSize > rhs.uncompressedSize
        }
        for entry in artwork {
            if let image = decodeIconEntry(entry, archive: archive) { return image }
        }
        return nil
    }

    private static func extractRootIconFallback(archive: Archive, appPrefix: String) -> UIImage? {
        let candidates = mainAppRootEntries(archive: archive, appPrefix: appPrefix)
            .filter { entry in
                guard imageExtensionRank(entry.path) != nil else { return false }
                let stem = iconStem(entry.path).lowercased()
                return stem.hasPrefix("appicon") || stem.hasPrefix("icon") || stem.hasPrefix("itunesartwork")
            }
        let sorted = candidates.sorted { lhs, rhs in
            let lStem = iconStem(lhs.path).lowercased()
            let rStem = iconStem(rhs.path).lowercased()
            let lKind = lStem.hasPrefix("appicon") ? 2 : (lStem.hasPrefix("itunesartwork") ? 1 : 0)
            let rKind = rStem.hasPrefix("appicon") ? 2 : (rStem.hasPrefix("itunesartwork") ? 1 : 0)
            if lKind != rKind { return lKind > rKind }
            let lScale = iconScaleRank(lhs.path)
            let rScale = iconScaleRank(rhs.path)
            if lScale != rScale { return lScale > rScale }
            if lhs.uncompressedSize != rhs.uncompressedSize {
                return lhs.uncompressedSize > rhs.uncompressedSize
            }
            return lhs.path < rhs.path
        }
        for entry in sorted {
            if let image = decodeIconEntry(entry, archive: archive) { return image }
        }
        return nil
    }
}
