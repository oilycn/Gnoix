//
//  AppBundleCustomizer.swift
//  Gnoix
//
//  安装前自定义配置落地引擎：
//  - 自定义图标（生成标准尺寸 PNG 并清除 CFBundleIconName，防止 Assets.car 覆盖）
//  - Info.plist 改造（名称 / 版本 / 文件共享 / 移除机型限制 / 最低系统版本 / 移除 Watch）
//  - 插件注入（主屏幕：Frameworks + LC_LOAD_DYLIB + CydiaSubstrate 依赖；沙盒：Tweaks/）
//

import Foundation
import UIKit

enum AppBundleCustomizer {
    private static let customIconBaseName60 = "GnoixCustomIcon60x60"
    private static let customIconBaseName76 = "GnoixCustomIcon76x76"
    private static let customIconBaseName83 = "GnoixCustomIcon83.5x83.5"

    // MARK: - 图标替换

    @discardableResult
    static func applyIconOverride(
        _ imageData: Data,
        toAppBundle appBundle: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let sourceImage = UIImage(data: imageData) else {
            NSLog("[AppBundleCustomizer] ⚠️ 自定义图标数据无法解码")
            return false
        }

        // 中心裁切为正方形，避免非 1:1 图片被拉伸
        let srcSize = sourceImage.size
        guard srcSize.width > 0, srcSize.height > 0 else { return false }

        let iconSpecs: [(fileName: String, pixelSize: CGFloat)] = [
            ("\(customIconBaseName60)@2x.png", 120),
            ("\(customIconBaseName60)@3x.png", 180),
            ("\(customIconBaseName76)@2x~ipad.png", 152),
            ("\(customIconBaseName83)@2x~ipad.png", 167)
        ]

        var writtenCount = 0
        for spec in iconSpecs {
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1.0
            format.opaque = true
            let rendered = UIGraphicsImageRenderer(
                size: CGSize(width: spec.pixelSize, height: spec.pixelSize),
                format: format
            ).image { ctx in
                UIColor.white.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: spec.pixelSize, height: spec.pixelSize))
                let scale = max(spec.pixelSize / srcSize.width, spec.pixelSize / srcSize.height)
                let drawW = srcSize.width * scale
                let drawH = srcSize.height * scale
                let drawX = (spec.pixelSize - drawW) / 2.0
                let drawY = (spec.pixelSize - drawH) / 2.0
                sourceImage.draw(in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
            }
            if let png = rendered.pngData() {
                let targetURL = appBundle.appendingPathComponent(spec.fileName)
                do {
                    try png.write(to: targetURL, options: .atomic)
                    writtenCount += 1
                } catch {
                    NSLog("[AppBundleCustomizer] ⚠️ 写入自定义图标 %@ 失败: %@", spec.fileName, error.localizedDescription)
                }
            }
        }
        guard writtenCount > 0 else { return false }

        let infoPlistURL = appBundle.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: infoPlistURL),
           var info = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
            // 清除 CFBundleIconName，否则 iOS 会继续优先读取 Assets.car 中的原图标
            info.removeValue(forKey: "CFBundleIconName")
            info["CFBundleIcons"] = [
                "CFBundlePrimaryIcon": [
                    "CFBundleIconFiles": [customIconBaseName60],
                    "UIPrerenderedIcon": true
                ]
            ]
            info["CFBundleIcons~ipad"] = [
                "CFBundlePrimaryIcon": [
                    "CFBundleIconFiles": [customIconBaseName60, customIconBaseName76, customIconBaseName83],
                    "UIPrerenderedIcon": true
                ]
            ]
            if let out = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) {
                try? out.write(to: infoPlistURL, options: .atomic)
            }
        }

        // 清理 LiveContainer 与 Gnoix 的图标缓存
        try? fileManager.removeItem(at: appBundle.appendingPathComponent("LCAppIconLight.png"))
        try? fileManager.removeItem(at: appBundle.appendingPathComponent("LCAppIconDark.png"))
        LCMachOHelper.invalidateAppIconCache(forBundleURL: appBundle)
        NSLog("[AppBundleCustomizer] 🎨 已替换应用图标（写入 %d 张标准尺寸 PNG）", writtenCount)
        return true
    }

    // MARK: - Info.plist 改造与瘦身

    @discardableResult
    static func applyInfoPlistAndCleanup(
        _ settings: PreInstallSettings,
        toAppBundle appBundle: URL,
        fileManager: FileManager = .default
    ) -> [String] {
        var logs: [String] = []

        if let iconData = settings.customIconPNGData {
            if applyIconOverride(iconData, toAppBundle: appBundle, fileManager: fileManager) {
                logs.append("已替换应用图标")
            } else {
                logs.append("⚠️ 自定义图标应用失败，保留原图标")
            }
        }

        let infoPlistURL = appBundle.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: infoPlistURL),
           var info = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
            var plistDirty = false

            if let ver = settings.trimmedVersion {
                if ver.range(of: #"^\d+(\.\d+){0,2}$"#, options: .regularExpression) != nil {
                    info["CFBundleShortVersionString"] = ver
                    plistDirty = true
                    logs.append("已修改版本号为 \(ver)")
                } else {
                    logs.append("⚠️ 版本号格式无效（\(ver)），已忽略")
                }
            }

            if settings.enableFileSharing {
                info["UIFileSharingEnabled"] = true
                info["LSSupportsOpeningDocumentsInPlace"] = true
                plistDirty = true
                logs.append("已开启「文件」App 访问权限")
            }

            if settings.removeDeviceRestrictions && info["UISupportedDevices"] != nil {
                info.removeValue(forKey: "UISupportedDevices")
                plistDirty = true
                logs.append("已移除 UISupportedDevices 机型限制")
            }

            if let minOS = settings.trimmedMinimumOSVersion {
                if minOS.range(of: #"^\d+(\.\d+){0,2}$"#, options: .regularExpression) != nil {
                    info["MinimumOSVersion"] = minOS
                    plistDirty = true
                    logs.append("已将 MinimumOSVersion 调整为 \(minOS)")
                } else {
                    logs.append("⚠️ 最低系统版本格式无效（\(minOS)），已忽略")
                }
            }

            if plistDirty,
               let out = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) {
                try? out.write(to: infoPlistURL, options: .atomic)
            }
        }

        if settings.removeWatchApp {
            var removedAny = false
            for watchDirName in ["Watch", "WatchKit", "com.apple.WatchPlaceholder"] {
                let watchURL = appBundle.appendingPathComponent(watchDirName)
                if fileManager.fileExists(atPath: watchURL.path) {
                    try? fileManager.removeItem(at: watchURL)
                    removedAny = true
                }
            }
            if removedAny {
                logs.append("已移除 Watch 应用目录（瘦身）")
            }
        }

        return logs
    }

    // MARK: - 插件解包与采集

    private static func collectDylibs(
        from importedURLs: [URL],
        sharedFileNames: Set<String>,
        sharedTweaksDir: URL?,
        into stagingDir: URL,
        fileManager: FileManager
    ) -> (files: [URL], warnings: [String]) {
        var collected: [URL] = []
        var warnings: [String] = []
        try? fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        if let sharedTweaksDir, !sharedFileNames.isEmpty {
            for name in sharedFileNames.sorted() {
                let src = sharedTweaksDir.appendingPathComponent(name)
                guard fileManager.fileExists(atPath: src.path) else {
                    warnings.append("未找到公共插件 \(name)")
                    continue
                }
                let dst = stagingDir.appendingPathComponent(name)
                try? fileManager.removeItem(at: dst)
                do {
                    try fileManager.copyItem(at: src, to: dst)
                    collected.append(dst)
                    let plistName = src.deletingPathExtension().lastPathComponent + ".plist"
                    let srcPlist = sharedTweaksDir.appendingPathComponent(plistName)
                    if fileManager.fileExists(atPath: srcPlist.path) {
                        let dstPlist = stagingDir.appendingPathComponent(plistName)
                        try? fileManager.removeItem(at: dstPlist)
                        try? fileManager.copyItem(at: srcPlist, to: dstPlist)
                    }
                } catch {
                    warnings.append("拷贝公共插件 \(name) 失败: \(error.localizedDescription)")
                }
            }
        }

        for url in importedURLs {
            guard fileManager.fileExists(atPath: url.path) else {
                warnings.append("未找到导入插件 \(url.lastPathComponent)")
                continue
            }
            let ext = url.pathExtension.lowercased()
            if ext == "deb" {
                do {
                    let extracted = try DebExtractor.extractDylibs(from: url, to: stagingDir)
                    for name in extracted {
                        let f = stagingDir.appendingPathComponent(name)
                        if fileManager.fileExists(atPath: f.path) && !collected.contains(f) {
                            collected.append(f)
                        }
                    }
                } catch {
                    warnings.append("解压 \(url.lastPathComponent) 失败: \(error.localizedDescription)")
                }
            } else if ext == "dylib" {
                let dst = stagingDir.appendingPathComponent(url.lastPathComponent)
                try? fileManager.removeItem(at: dst)
                do {
                    try fileManager.copyItem(at: url, to: dst)
                    if !collected.contains(dst) {
                        collected.append(dst)
                    }
                } catch {
                    warnings.append("拷贝 \(url.lastPathComponent) 失败: \(error.localizedDescription)")
                }
            } else {
                warnings.append("不支持的插件格式: \(url.lastPathComponent)")
            }
        }

        return (collected, warnings)
    }

    // MARK: - 主屏幕签名：注入 Frameworks + LC_LOAD_DYLIB

    static func injectTweaksForSpringboard(
        _ settings: PreInstallSettings,
        intoAppBundle appBundle: URL,
        sharedTweaksDir: URL?,
        fileManager: FileManager = .default
    ) -> (injected: [String], warnings: [String]) {
        guard !settings.selectedSharedTweakFileNames.isEmpty || !settings.importedTweakFileURLs.isEmpty else {
            return ([], [])
        }
        let tempDir = fileManager.temporaryDirectory.appendingPathComponent("GnoixInjectTweaks_\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: tempDir) }

        let collected = collectDylibs(
            from: settings.importedTweakFileURLs,
            sharedFileNames: settings.selectedSharedTweakFileNames,
            sharedTweaksDir: sharedTweaksDir,
            into: tempDir,
            fileManager: fileManager
        )
        var warnings = collected.warnings
        guard !collected.files.isEmpty else {
            return ([], warnings)
        }

        let infoPlistURL = appBundle.appendingPathComponent("Info.plist")
        guard let infoData = try? Data(contentsOf: infoPlistURL),
              let info = (try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)) as? [String: Any],
              let execName = info["CFBundleExecutable"] as? String, !execName.isEmpty else {
            warnings.append("无法定位主可执行文件，跳过插件注入")
            return ([], warnings)
        }
        let mainExecURL = appBundle.appendingPathComponent(execName)
        guard fileManager.fileExists(atPath: mainExecURL.path) else {
            warnings.append("未找到主可执行文件 \(execName)，跳过插件注入")
            return ([], warnings)
        }

        let frameworksDir = appBundle.appendingPathComponent("Frameworks", isDirectory: true)
        try? fileManager.createDirectory(at: frameworksDir, withIntermediateDirectories: true)

        var injectedNames: [String] = []
        var needsSubstrate = false

        for dylib in collected.files {
            let fileName = dylib.lastPathComponent
            let dst = frameworksDir.appendingPathComponent(fileName)
            try? fileManager.removeItem(at: dst)
            do {
                try fileManager.copyItem(at: dylib, to: dst)
                _ = LCMachOHelper.patchTweakDylib(atPath: dst.path)
                chmod(dst.path, 0o755)
            } catch {
                warnings.append("写入 Frameworks/\(fileName) 失败: \(error.localizedDescription)")
                continue
            }

            let deps = LCMachOHelper.loadedDylibPaths(inExecutable: dst.path)
            if deps.contains(where: { $0.localizedCaseInsensitiveContains("CydiaSubstrate") }) {
                needsSubstrate = true
            }

            let res = LCMachOHelper.injectDylibLoadCommand(
                "@executable_path/Frameworks/\(fileName)",
                intoExecutable: mainExecURL.path,
                weak: false
            )
            if res == 0 {
                warnings.append("主程序空间不足，无法向 \(execName) 注入 \(fileName)")
                try? fileManager.removeItem(at: dst)
                continue
            }
            injectedNames.append(fileName)
        }

        if needsSubstrate {
            let dstSubstrate = frameworksDir.appendingPathComponent("CydiaSubstrate.framework", isDirectory: true)
            if !fileManager.fileExists(atPath: dstSubstrate.path),
               let srcSubstrate = Bundle.main.privateFrameworksURL?.appendingPathComponent("CydiaSubstrate.framework"),
               fileManager.fileExists(atPath: srcSubstrate.path) {
                do {
                    try fileManager.copyItem(at: srcSubstrate, to: dstSubstrate)
                    try? fileManager.removeItem(at: dstSubstrate.appendingPathComponent("_CodeSignature"))
                    let bin = dstSubstrate.appendingPathComponent("CydiaSubstrate")
                    if fileManager.fileExists(atPath: bin.path) {
                        chmod(bin.path, 0o755)
                    }
                    NSLog("[AppBundleCustomizer] 📦 已自动补入 CydiaSubstrate.framework 依赖")
                } catch {
                    warnings.append("自动补入 CydiaSubstrate.framework 失败: \(error.localizedDescription)")
                }
            }
        }

        return (injectedNames, warnings)
    }

    // MARK: - 沙盒安装：解包导入插件到目标 App 的 Tweaks/ 目录

    static func stageTweaksForSandbox(
        _ settings: PreInstallSettings,
        intoAppBundle appBundle: URL,
        fileManager: FileManager = .default
    ) -> (copiedDylibs: [String], warnings: [String]) {
        guard !settings.importedTweakFileURLs.isEmpty else {
            return ([], [])
        }
        let tweaksDir = appBundle.appendingPathComponent("Tweaks", isDirectory: true)
        let collected = collectDylibs(
            from: settings.importedTweakFileURLs,
            sharedFileNames: [],
            sharedTweaksDir: nil,
            into: tweaksDir,
            fileManager: fileManager
        )
        for dylib in collected.files {
            _ = LCMachOHelper.patchTweakDylib(atPath: dylib.path)
            chmod(dylib.path, 0o755)
        }
        return (collected.files.map(\.lastPathComponent), collected.warnings)
    }
}
