//
//  GnoixMCPHostBridge.swift
//  Gnoix / Container
//
//  宿主侧 MCP 桥接实现与动态弹窗容器：
//  - 向 `GnoixMCPRegistry` 提供容器状态指标、局域网 IP、插件导入与容器调试工具（含多容器/会话扩展）；
//  - 未安装 `MCPPlugin` 时展示一键安装/本地导入引导页，热加载后自动无缝切换为完整控制台。
//

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import GnoixPluginKit
import SQLite3

@MainActor
final class GnoixMCPHostBridge: GnoixMCPHostBridging {
    static let shared = GnoixMCPHostBridge()

    private init() {}

    /// install_from_url 异步任务注册表（内存态，重启失效）
    private var installJobs: [String: [String: Any]] = [:]

    var primaryLANIPv4: String? {
        NetworkInterface.primaryLANIPv4()
    }

    func statusMetrics() -> (installedAppsCount: Int, sharedTweaksCount: Int, isJITEnabled: Bool) {
        let cm = GnoixContainerManager.shared
        return (
            installedAppsCount: cm.installedApps.count,
            sharedTweaksCount: cm.getSharedTweaks().count,
            isJITEnabled: LCMachOHelper.isJITEnabled()
        )
    }

    func importTweakFile(at tempURL: URL, appId: String?, isShared: Bool) async throws -> String {
        let cm = GnoixContainerManager.shared
        if isShared {
            let installed = try await cm.importSharedTweak(from: tempURL)
            return "已成功导入公共插件: \(installed.joined(separator: ", "))"
        }
        guard let appId,
              let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
            throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "缺少 app_id 或未找到应用"])
        }
        let installed = try await cm.importTweak(from: tempURL, for: app)
        return "已成功为应用「\(app.name)」导入插件: \(installed.joined(separator: ", "))"
    }

    func executeContainerTool(name toolName: String, arguments: [String: Any]) async throws -> String {
        let cm = GnoixContainerManager.shared
        switch toolName {
        case "list_sandbox_apps":
            let apps = cm.installedApps.map { app -> [String: Any] in
                return [
                    "id": app.id,
                    "name": app.name,
                    "bundleId": app.bundleId,
                    "version": app.version,
                    "size": app.sizeString,
                    "isPinned": app.isPinned,
                    "launchMode": cm.launchMode(for: app).displayName,
                    "installedDate": ISO8601DateFormatter().string(from: app.installedDate),
                    "tweaksCount": app.tweaksCount,
                    "enabledTweaksCount": app.enabledTweaksCount
                ]
            }
            let data = try JSONSerialization.data(withJSONObject: apps, options: [.prettyPrinted])
            return String(data: data, encoding: .utf8) ?? "[]"

        case "get_app_info":
            guard let appId = arguments["app_id"] as? String,
                  let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId || $0.bundleId == appId }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到应用 ID/名称: \(arguments["app_id"] ?? "")"])
            }
            let tweaks = cm.getTweaks(for: app).map { t -> [String: Any] in
                return ["id": t.id, "name": t.name, "fileName": t.fileName, "size": t.fileSizeString, "isEnabled": t.isEnabled]
            }
            let sharedEnabled = cm.enabledSharedTweakFileNames(for: app)
            let sharedTweaks = cm.getSharedTweaks().map { t -> [String: Any] in
                return ["id": t.id, "name": t.name, "fileName": t.fileName, "isEnabledForApp": sharedEnabled.contains(t.fileName)]
            }
            let executablePath = app.appURL.appendingPathComponent(app.appURL.deletingPathExtension().lastPathComponent).path
            let isDylib = LCMachOHelper.isMachODylib(executablePath)
            let hasTweakLoader = LCMachOHelper.hasTweakLoaderLoadCommand(inExecutable: executablePath)
            let codeSigValid = LCMachOHelper.checkCodeSignature(executablePath)

            let info: [String: Any] = [
                "id": app.id,
                "name": app.name,
                "bundleId": app.bundleId,
                "version": app.version,
                "folderName": app.folderName,
                "dataUUID": app.dataUUID,
                "appURL": app.appURL.path,
                "size": app.sizeString,
                "launchMode": cm.launchMode(for: app).displayName,
                "isJITEnabled": app.isJITEnabled,
                "machO": [
                    "isPatchedDylib": isDylib,
                    "hasTweakLoader": hasTweakLoader,
                    "codeSignatureValid": codeSigValid
                ],
                "localTweaks": tweaks,
                "sharedTweaks": sharedTweaks
            ]
            let data = try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted])
            return String(data: data, encoding: .utf8) ?? "{}"

        case "list_tweaks":
            let targetAppId = arguments["app_id"] as? String
            var result: [String: Any] = [:]
            if let appId = targetAppId, let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) {
                let localTweaks = cm.getTweaks(for: app).map { t -> [String: Any] in
                    return ["id": t.id, "name": t.name, "fileName": t.fileName, "size": t.fileSizeString, "isEnabled": t.isEnabled, "path": t.fileURL.path]
                }
                let enabledShared = cm.enabledSharedTweakFileNames(for: app)
                let sharedTweaks = cm.getSharedTweaks().map { t -> [String: Any] in
                    return ["id": t.id, "name": t.name, "fileName": t.fileName, "size": t.fileSizeString, "isEnabledForApp": enabledShared.contains(t.fileName), "appliedToAllApps": cm.isSharedTweakAppliedToAllApps(t), "path": t.fileURL.path]
                }
                result["app_id"] = app.id
                result["app_name"] = app.name
                result["local_tweaks"] = localTweaks
                result["shared_tweaks"] = sharedTweaks
            } else {
                let globalShared = cm.getSharedTweaks().map { t -> [String: Any] in
                    return ["id": t.id, "name": t.name, "fileName": t.fileName, "size": t.fileSizeString, "appliedToAllApps": cm.isSharedTweakAppliedToAllApps(t), "path": t.fileURL.path]
                }
                result["global_shared_tweaks"] = globalShared
                result["shared_tweaks_dir"] = cm.sharedTweaksDirectory.path
            }
            let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted])
            return String(data: data, encoding: .utf8) ?? "{}"

        case "toggle_tweak":
            guard let appId = arguments["app_id"] as? String,
                  let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
            }
            guard let tweakId = arguments["tweak_id"] as? String else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 tweak_id 参数"])
            }
            let enabled = arguments["enabled"] as? Bool ?? true
            let isShared = arguments["is_shared"] as? Bool ?? false

            if isShared {
                guard let tweak = cm.getSharedTweaks().first(where: { $0.id == tweakId || $0.name == tweakId || $0.fileName == tweakId }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "公共插件不存在: \(tweakId)"])
                }
                cm.setSharedTweak(tweak, enabled: enabled, for: app)
                return "公共插件「\(tweak.name)」在应用「\(app.name)」中已设为: \(enabled ? "启用" : "停用")"
            } else {
                guard let tweak = cm.getTweaks(for: app).first(where: { $0.id == tweakId || $0.name == tweakId || $0.fileName == tweakId }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用插件不存在: \(tweakId)"])
                }
                try cm.toggleTweak(tweak, isEnabled: enabled, for: app)
                return "独立插件「\(tweak.name)」已成功设置为: \(enabled ? "启用 (.dylib)" : "停用 (.disabled)")"
            }

        case "delete_tweak":
            guard let tweakId = arguments["tweak_id"] as? String else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 tweak_id 参数"])
            }
            let isShared = arguments["is_shared"] as? Bool ?? false

            if isShared {
                guard let tweak = cm.getSharedTweaks().first(where: { $0.id == tweakId || $0.name == tweakId || $0.fileName == tweakId }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "公共插件不存在: \(tweakId)"])
                }
                try cm.deleteSharedTweak(tweak)
                return "已成功删除公共插件: \(tweak.name)"
            } else {
                guard let appId = arguments["app_id"] as? String,
                      let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "缺少 app_id 或未找到应用"])
                }
                guard let tweak = cm.getTweaks(for: app).first(where: { $0.id == tweakId || $0.name == tweakId || $0.fileName == tweakId }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用插件不存在: \(tweakId)"])
                }
                try cm.deleteTweak(tweak, for: app)
                return "已成功从应用「\(app.name)」中删除插件: \(tweak.name)"
            }

        case "list_embedded_tweaks":
            guard let appId = arguments["app_id"] as? String,
                  let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
            }
            let embedded = cm.getEmbeddedTweaks(for: app).map { t -> [String: Any] in
                return ["id": t.id, "name": t.name, "fileName": t.fileName, "size": t.fileSizeString, "isEnabled": t.isEnabled, "path": t.fileURL.path]
            }
            let result: [String: Any] = ["app_id": app.id, "app_name": app.name, "embedded_tweaks": embedded]
            let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted])
            return String(data: data, encoding: .utf8) ?? "{}"

        case "toggle_embedded_tweak":
            guard let appId = arguments["app_id"] as? String,
                  let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
            }
            guard let tweakId = arguments["tweak_id"] as? String else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 tweak_id 参数"])
            }
            let enabled = arguments["enabled"] as? Bool ?? true
            guard let tweak = cm.getEmbeddedTweaks(for: app).first(where: { $0.id == tweakId || $0.name == tweakId || $0.fileName == tweakId }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "内嵌插件不存在: \(tweakId)"])
            }
            try cm.toggleEmbeddedTweak(tweak, isEnabled: enabled, for: app)
            return "内嵌插件「\(tweak.name)」在应用「\(app.name)」中已设为: \(enabled ? "启用" : "停用")"

        case "set_shared_tweak_all_apps":
            guard let tweakId = arguments["tweak_id"] as? String else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 tweak_id 参数"])
            }
            let enabled = arguments["enabled"] as? Bool ?? true
            guard let tweak = cm.getSharedTweaks().first(where: { $0.id == tweakId || $0.name == tweakId || $0.fileName == tweakId }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "公共插件不存在: \(tweakId)"])
            }
            cm.setSharedTweakAppliedToAllApps(tweak, enabled: enabled)
            return "公共插件「\(tweak.name)」对全部应用已设为: \(enabled ? "启用" : "停用")"

        case "clean_all_tweaks":
            guard let appId = arguments["app_id"] as? String,
                  let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
            }
            try cm.cleanAllTweaks(for: app)
            return "已清理应用「\(app.name)」的全部独立插件"

        case "install_tweak":
            // url 下载 / path 设备路径 / base64+file_name 落临时文件；shared=true 导入公共库，否则需 app_id
            let isShared = arguments["shared"] as? Bool ?? arguments["is_shared"] as? Bool ?? false
            let fileURL: URL
            if let urlStr = arguments["url"] as? String, let url = URL(string: urlStr) {
                let (tmp, _) = try await URLSession.shared.download(from: url)
                let name = (arguments["file_name"] as? String) ?? url.lastPathComponent
                fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(name.isEmpty ? "tweak.dylib" : name)
                try? FileManager.default.removeItem(at: fileURL)
                try FileManager.default.moveItem(at: tmp, to: fileURL)
            } else if let path = arguments["path"] as? String, !path.isEmpty {
                fileURL = URL(fileURLWithPath: path)
            } else if let b64 = arguments["base64"] as? String,
                      let data = Data(base64Encoded: b64) {
                let name = (arguments["file_name"] as? String) ?? "tweak.dylib"
                fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                try data.write(to: fileURL)
            } else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "需要 url / path / base64 之一"])
            }
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "插件文件不存在: \(fileURL.path)"])
            }
            return try await importTweakFile(at: fileURL, appId: arguments["app_id"] as? String, isShared: isShared)

        case "update_app_config":
            guard let appId = arguments["app_id"] as? String,
                  let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
            }
            var logs: [String] = []
            if let modeStr = arguments["launch_mode"] as? String {
                if let mode = ContainerAppLaunchMode(rawValue: modeStr) {
                    cm.setLaunchMode(mode, for: app)
                    logs.append("启动模式更新为: \(mode.displayName)")
                }
            }
            if let pin = arguments["pin"] as? Bool {
                if cm.isAppPinned(app) != pin {
                    cm.togglePinApp(app)
                    logs.append("置顶状态设置为: \(pin)")
                }
            }
            if let jit = arguments["jit"] as? Bool {
                cm.setJITEnabled(jit, for: app)
                logs.append("JIT 设置为: \(jit)")
            }
            return logs.isEmpty ? "未指定变更项" : logs.joined(separator: "\n")

        case "inspect_macho":
            guard let targetPath = arguments["path"] as? String else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 path 参数"])
            }
            let resolvedPath: String
            if targetPath.hasPrefix("/") {
                resolvedPath = targetPath
            } else {
                if let app = cm.installedApps.first(where: { $0.id == targetPath || $0.name == targetPath }) {
                    resolvedPath = app.appURL.appendingPathComponent(app.appURL.deletingPathExtension().lastPathComponent).path
                } else {
                    resolvedPath = cm.applicationsDirectory.appendingPathComponent(targetPath).path
                }
            }

            let fm = FileManager.default
            guard fm.fileExists(atPath: resolvedPath) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "文件不存在: \(resolvedPath)"])
            }

            let isMachO = LCMachOHelper.isMachOFile(resolvedPath)
            let isDylib = LCMachOHelper.isMachODylib(resolvedPath)
            let isPatched = LCMachOHelper.isMachOProperlyPatchedDylib(resolvedPath)
            let codeSig = LCMachOHelper.checkCodeSignature(resolvedPath)
            let hasTweakLoader = LCMachOHelper.hasTweakLoaderLoadCommand(inExecutable: resolvedPath)
            let jbDeps = LCMachOHelper.unsupportedJailbreakDependencies(inBundle: resolvedPath)
            let attr = (try? fm.attributesOfItem(atPath: resolvedPath)) ?? [:]
            let fileSize = (attr[.size] as? Int64) ?? 0
            let sizeStr = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)

            let res: [String: Any] = [
                "path": resolvedPath,
                "fileSize": sizeStr,
                "isMachOFile": isMachO,
                "isMachODylib": isDylib,
                "isPatchedDylibForContainer": isPatched,
                "codeSignatureValid": codeSig,
                "hasTweakLoader": hasTweakLoader,
                "jailbreakDependencies": jbDeps
            ]
            let data = try JSONSerialization.data(withJSONObject: res, options: [.prettyPrinted])
            return String(data: data, encoding: .utf8) ?? "{}"

        case "resign_app_tweaks":
            guard let appId = arguments["app_id"] as? String,
                  let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
            }
            cm.resignTweaksDirectory(cm.getTweaksDirectory(for: app), for: app)
            cm.invalidateSignatureTag(for: app)
            return "应用「\(app.name)」的全部插件目录已完成重新签名与权限校准"

        case "launch_app":
            guard let appId = arguments["app_id"] as? String,
                  let baseApp = cm.installedApps.first(where: { $0.id == appId || $0.name == appId }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
            }
            // data_uuid 指定数据容器（多开账号）；缺省为默认容器
            let app: ContainerAppItem
            if let dataUUID = arguments["data_uuid"] as? String, !dataUUID.isEmpty, dataUUID != baseApp.dataUUID {
                guard ContainerDataProfileManager.shared.profileRefs(for: baseApp).contains(where: { $0.uuid == dataUUID }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "数据容器不存在: \(dataUUID)"])
                }
                app = ContainerAppItem(
                    id: "\(baseApp.id)#\(dataUUID)",
                    name: ContainerDataProfileManager.shared.displayName(for: baseApp, dataUUID: dataUUID),
                    bundleId: baseApp.bundleId,
                    version: baseApp.version,
                    folderName: baseApp.folderName,
                    dataUUID: dataUUID,
                    appURL: baseApp.appURL,
                    iconImage: baseApp.iconImage,
                    sizeString: baseApp.sizeString,
                    installedDate: baseApp.installedDate,
                    dataDirectoryError: nil,
                    isJITEnabled: baseApp.isJITEnabled
                )
            } else {
                app = baseApp
            }
            let mode = arguments["mode"] as? String ?? "follow_config"
            if mode == "jit" {
                Task {
                    await GnoixContainerService.shared.launchAppWithInternalJIT(app)
                }
                return "已触发应用「\(app.name)」JIT 模式启动"
            } else if mode == "multitask" {
                GnoixContainerService.shared.launchAppInMultitask(app)
                return "已在多任务浮窗中启动应用「\(app.name)」"
            } else if mode == "classic" {
                GnoixContainerService.shared.launchApp(app, withJIT: false, forceClassic: true)
                return "已通过经典全屏单开启动应用「\(app.name)」"
            } else {
                GnoixContainerService.shared.launchApp(app)
                return "已按默认配置启动应用「\(app.name)」"
            }

        case "terminate_app":
            // data_uuid 指定单个会话；缺省关闭全部（兼容旧行为）
            if let dataUUID = arguments["data_uuid"] as? String, !dataUUID.isEmpty {
                guard GnoixMultitaskManager.shared.sessions.contains(where: { $0.id == dataUUID }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "会话不存在: \(dataUUID)"])
                }
                GnoixMultitaskManager.shared.terminateSession(dataUUID)
                return "已关闭会话: \(dataUUID)"
            }
            GnoixMultitaskManager.shared.terminateAllSessions()
            return "已关闭全部多任务客态进程"

        case "list_sessions":
            let manager = GnoixMultitaskManager.shared
            let sessions = manager.sessions.map { session -> [String: Any] in
                [
                    "id": session.id,
                    "dataUUID": session.id,
                    "folderName": session.app.folderName,
                    "bundleId": session.app.bundleId,
                    "appName": session.app.name,
                    "displayName": session.displayName,
                    "pid": Int(session.sceneVC.pid),
                    "running": session.isRunning,
                    "minimized": session.isMinimized,
                    "maximized": session.isMaximized,
                    "focused": manager.focusedSessionID == session.id,
                    "keepAlive": session.keepAliveInBackground,
                    "scale": Double(session.scaleRatio),
                    "frame": {
                        let v = session.sceneVC.view
                        let f = v.window.map { v.convert(v.bounds, to: $0) } ?? v.frame
                        return ["x": Double(f.origin.x), "y": Double(f.origin.y),
                                "width": Double(f.width), "height": Double(f.height)]
                    }()
                ]
            }
            let data = try JSONSerialization.data(withJSONObject: sessions, options: [.prettyPrinted])
            return String(data: data, encoding: .utf8) ?? "[]"

        case "focus_session":
            guard let dataUUID = arguments["data_uuid"] as? String, !dataUUID.isEmpty else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 data_uuid 参数"])
            }
            guard GnoixMultitaskManager.shared.sessions.contains(where: { $0.id == dataUUID }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "会话不存在: \(dataUUID)"])
            }
            GnoixMultitaskManager.shared.restoreAndFocus(sessionID: dataUUID)
            return "已聚焦会话: \(dataUUID)"

        case "host_screenshot":
            // 可选 data_uuid 指定会话窗口；缺省截宿主 key window。返回 JPEG 文件路径（与客态截图工具一致）
            let view: UIView
            if let dataUUID = arguments["data_uuid"] as? String, !dataUUID.isEmpty {
                guard let session = GnoixMultitaskManager.shared.sessions.first(where: { $0.id == dataUUID }) else {
                    throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "会话不存在: \(dataUUID)"])
                }
                view = session.sceneVC.view
            } else if let key = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows })
                .first(where: { $0.isKeyWindow }) {
                view = key
            } else {
                throw NSError(domain: "GnoixMCP", code: 500, userInfo: [NSLocalizedDescriptionKey: "没有可截图的窗口"])
            }
            let bounds = view.bounds
            guard bounds.width > 1 else {
                throw NSError(domain: "GnoixMCP", code: 500, userInfo: [NSLocalizedDescriptionKey: "窗口尺寸为 0，无法截图"])
            }
            let renderer = UIGraphicsImageRenderer(bounds: bounds)
            var image = renderer.image { ctx in
                if !view.drawHierarchy(in: bounds, afterScreenUpdates: false) {
                    view.layer.render(in: ctx.cgContext)
                }
            }
            let maxWidth = CGFloat(arguments["max_width"] as? Int ?? 600)
            let pixelWidth = image.size.width * image.scale
            if maxWidth > 0, pixelWidth > maxWidth {
                let ratio = maxWidth / pixelWidth
                let size = CGSize(width: floor(image.size.width * ratio), height: floor(image.size.height * ratio))
                let format = UIGraphicsImageRendererFormat.default()
                format.scale = image.scale
                let base = image
                image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    base.draw(in: CGRect(origin: .zero, size: size))
                }
            }
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let dir = docs.appendingPathComponent("GnoixRemoteControl", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let target = dir.appendingPathComponent("host-\(Int(Date().timeIntervalSince1970)).jpg")
            try image.jpegData(compressionQuality: 0.8)?.write(to: target)
            return "截图已保存: \(target.path)"

        case "container_isolation":
            // 多开隔离诊断：每个应用/数据容器的 LCContainerInfo 实际值
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            var rows: [[String: Any]] = []
            for app in cm.installedApps {
                for profile in ContainerDataProfileManager.shared.listProfiles(for: app) {
                    let infoURL = docs.appendingPathComponent("Data/Application/\(profile.id)/LCContainerInfo.plist")
                    let info = (try? Data(contentsOf: infoURL)).flatMap {
                        (try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil)) as? [String: Any]
                    } ?? [:]
                    rows.append([
                        "app": app.name, "folderName": app.folderName, "bundleId": app.bundleId,
                        "profile": profile.name, "dataUUID": profile.id, "isActive": profile.isActive,
                        "keychainGroupId": info["keychainGroupId"] ?? NSNull(),
                        "isolateAppGroup": info["isolateAppGroup"] ?? NSNull(),
                        "spoofIdentifierForVendor": info["spoofIdentifierForVendor"] ?? NSNull(),
                        "spoofedIdentifierForVendor": info["spoofedIdentifierForVendor"] ?? NSNull()
                    ])
                }
            }
            let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted])
            return String(data: data, encoding: .utf8) ?? "[]"

        case "signing_status":
            let sign = AutoSignManager.shared
            let cert = sign.certInfo
            let status: [String: Any] = [
                "hasPairingFile": sign.pairingFile != nil,
                "pairingCredentialRejected": sign.pairingCredentialRejected,
                "certificateName": cert.certificateName,
                "teamID": cert.teamID,
                "teamName": cert.teamName ?? NSNull(),
                "expirationDate": cert.expirationDate.map { ISO8601DateFormatter().string(from: $0) } ?? NSNull(),
                "isJITEnabled": LCMachOHelper.isJITEnabled()
            ]
            let data = try JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted])
            return String(data: data, encoding: .utf8) ?? "{}"


        case "install_ipa":
            // ipa_path 设备路径，或 ipa_base64+file_name 落临时文件；走容器原生导入签名
            let ipaURL: URL
            if let path = arguments["ipa_path"] as? String, !path.isEmpty {
                ipaURL = URL(fileURLWithPath: path)
            } else if let b64 = arguments["ipa_base64"] as? String,
                      let data = Data(base64Encoded: b64) {
                let name = (arguments["file_name"] as? String) ?? "install.ipa"
                ipaURL = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                try data.write(to: ipaURL)
            } else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "需要 ipa_path 或 ipa_base64"])
            }
            guard FileManager.default.fileExists(atPath: ipaURL.path) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "IPA 不存在: \(ipaURL.path)"])
            }
            let result = await cm.installIPAIntoContainer(ipaURL: ipaURL)
            if !result.success {
                throw NSError(domain: "GnoixMCP", code: 500, userInfo: [NSLocalizedDescriptionKey: result.message])
            }
            return result.message

        case "install_from_url":
            guard let urlStr = arguments["url"] as? String, let url = URL(string: urlStr) else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 url 参数"])
            }
            let jobID = UUID().uuidString
            installJobs[jobID] = ["job_id": jobID, "status": "running", "url": urlStr]
            Task { @MainActor in
                do {
                    let (tmp, _) = try await URLSession.shared.download(from: url)
                    self.installJobs[jobID]?["status"] = "installing"
                    let dest = FileManager.default.temporaryDirectory
                        .appendingPathComponent(url.lastPathComponent.isEmpty ? "download.ipa" : url.lastPathComponent)
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: tmp, to: dest)
                    let result = await cm.installIPAIntoContainer(ipaURL: dest)
                    self.installJobs[jobID]?["status"] = result.success ? "done" : "failed"
                    self.installJobs[jobID]?["message"] = result.message
                } catch {
                    self.installJobs[jobID]?["status"] = "failed"
                    self.installJobs[jobID]?["message"] = error.localizedDescription
                }
            }
            return "已创建安装任务 job_id=\(jobID)，用 job_status 轮询"

        case "job_status":
            guard let jobID = arguments["job_id"] as? String, let job = installJobs[jobID] else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "任务不存在: \(arguments["job_id"] ?? "")"])
            }
            let data = try JSONSerialization.data(withJSONObject: job, options: [.prettyPrinted])
            return String(data: data, encoding: .utf8) ?? "{}"

        case "uninstall_app":
            guard let appId = arguments["app_id"] as? String,
                  let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId || $0.folderName == appId }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
            }
            // deleteApp 内部先终止该应用全部会话；keep_data=true 保留数据容器
            let keepData = arguments["keep_data"] as? Bool ?? false
            cm.deleteApp(app, deleteData: !keepData)
            return "已卸载「\(app.name)」\(keepData ? "（保留数据容器）" : "")"

        case "keepalive", "set_keepalive":
            guard let dataUUID = (arguments["data_uuid"] as? String) ?? (arguments["id"] as? String), !dataUUID.isEmpty,
                  let session = GnoixMultitaskManager.shared.sessions.first(where: { $0.id == dataUUID }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "会话不存在: \(arguments["data_uuid"] ?? arguments["id"] ?? "")"])
            }
            let target = (arguments["enabled"] as? Bool) ?? (arguments["flag"] as? Bool) ?? !session.keepAliveInBackground
            if session.keepAliveInBackground != target {
                GnoixMultitaskManager.shared.toggleBackgroundKeepAlive(for: dataUUID)
            }
            return "会话 \(dataUUID) 后台保活: \(target)"

        case "window_action":
            guard let dataUUID = (arguments["data_uuid"] as? String) ?? (arguments["id"] as? String),
                  let action = arguments["action"] as? String else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "需要 id（dataUUID）与 action"])
            }
            let manager = GnoixMultitaskManager.shared
            if action == "closeAll" {
                manager.terminateAllSessions()
                return "已关闭全部会话"
            }
            guard let session = manager.sessions.first(where: { $0.id == dataUUID }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "会话不存在: \(dataUUID)"])
            }
            let flag = arguments["flag"] as? Bool
            switch action {
            case "focus", "restore":
                manager.restoreAndFocus(sessionID: dataUUID)
            case "close", "terminate":
                manager.terminateSession(dataUUID)
            case "minimize":
                manager.setMinimized(true, for: dataUUID)
            case "setMinimized":
                manager.setMinimized(flag ?? true, for: dataUUID)
            case "maximize", "setMaximized":
                let target = action == "maximize" ? !session.isMaximized : (flag ?? true)
                if session.isMaximized != target { manager.toggleMaximize(for: dataUUID) }
            case "pip", "setPiP":
                let target = action == "pip" ? !session.isInPiP : (flag ?? true)
                if target { manager.startPiP(for: dataUUID) } else { manager.stopPiP() }
            case "rotate":
                manager.toggleOrientation(for: dataUUID)
            case "scale":
                guard let value = arguments["value"] as? Double else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "scale 需要 value"])
                }
                manager.setScale(CGFloat(value), for: dataUUID)
            case "keepalive":
                let target = flag ?? !session.keepAliveInBackground
                if session.keepAliveInBackground != target { manager.toggleBackgroundKeepAlive(for: dataUUID) }
            case "restart":
                manager.restartSession(dataUUID)
            case "url":
                guard let text = arguments["text"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "url 需要 text"])
                }
                manager.forwardURLScheme(text, to: dataUUID)
            case "nativeWindow":
                manager.openInNativeWindow(sessionID: dataUUID)
            case "savePreference":
                manager.saveWindowPreference(for: session)
            case "memoryWarning":
                manager.handleMemoryPressure()
            case "nativeAttach", "statusBar":
                throw NSError(domain: "GnoixMCP", code: 501, userInfo: [NSLocalizedDescriptionKey: "window_action=\(action) 宿主无对应 API"])
            default:
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "未知 window_action: \(action)"])
            }
            return "window_action \(action) 已执行: \(dataUUID)"

        case "list_containers", "create_container", "rename_container", "delete_container", "clone_app", "set_container_isolation":
            // 多开容器管理：app_id 按 id/name/folderName/bundleId 解析
            guard let appId = arguments["app_id"] as? String,
                  let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId || $0.folderName == appId || $0.bundleId == appId }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(arguments["app_id"] ?? "")"])
            }
            let pm = ContainerDataProfileManager.shared
            func profileJSON(_ p: ContainerDataProfile) -> [String: Any] {
                ["uuid": p.id, "name": p.name, "isActive": p.isActive, "sizeBytes": p.sizeBytes,
                 "isolateAppGroup": p.isolateAppGroup, "spoofIdentifierForVendor": p.spoofIdentifierForVendor]
            }
            switch toolName {
            case "list_containers":
                let rows = pm.listProfiles(for: app).map(profileJSON)
                let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted])
                return String(data: data, encoding: .utf8) ?? "[]"
            case "create_container":
                let profile = pm.createProfile(for: app, name: (arguments["name"] as? String) ?? "")
                // 新容器默认隔离：createContainerDataDirectory 已写 isolate/spoof 默认值时以实际值为准回读
                let created = pm.listProfiles(for: app).first(where: { $0.id == profile.id }) ?? profile
                let data = try JSONSerialization.data(withJSONObject: profileJSON(created), options: [.prettyPrinted])
                return String(data: data, encoding: .utf8) ?? "{}"
            case "rename_container":
                guard let uuid = arguments["data_uuid"] as? String, let name = arguments["name"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "rename_container 需要 data_uuid 与 name"])
                }
                pm.renameProfile(uuid, to: name, for: app)
                return "容器 \(uuid) 已改名为 \(name)"
            case "delete_container":
                guard let uuid = arguments["data_uuid"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "delete_container 需要 data_uuid"])
                }
                if GnoixMultitaskManager.shared.sessions.contains(where: { $0.id == uuid && $0.isRunning }) {
                    throw NSError(domain: "GnoixMCP", code: 409, userInfo: [NSLocalizedDescriptionKey: "容器 \(uuid) 正在运行，请先 terminate_app(data_uuid) 再删除"])
                }
                guard pm.deleteProfile(uuid, for: app) else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "删除失败：容器不存在或为唯一容器"])
                }
                return "容器 \(uuid) 已删除"
            case "clone_app":
                let result = await cm.cloneInstalledApp(app)
                if !result.success {
                    throw NSError(domain: "GnoixMCP", code: 500, userInfo: [NSLocalizedDescriptionKey: result.message])
                }
                return result.message
            default: // set_container_isolation
                guard let uuid = arguments["data_uuid"] as? String else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "set_container_isolation 需要 data_uuid"])
                }
                pm.setIsolation(for: uuid,
                                isolateAppGroup: arguments["isolate_app_group"] as? Bool,
                                spoofIdentifierForVendor: arguments["spoof_idfv"] as? Bool)
                return "容器 \(uuid) 隔离设置已更新（下次启动生效）"
            }

        case "fs_list", "fs_read", "fs_write", "fs_delete", "fs_mkdir", "fs_stat", "fs_move":
            return try executeFSTool(name: toolName, arguments: arguments)

        case "host_logs":
            // 宿主系统日志：内存环（SystemLogManager.logs）+ 落盘文件尾部，filter 子串过滤
            let limit = min(max(arguments["limit"] as? Int ?? 200, 1), 2000)
            let filter = (arguments["filter"] as? String)?.lowercased()
            func matches(_ line: String) -> Bool {
                guard let filter, !filter.isEmpty else { return true }
                return line.lowercased().contains(filter)
            }
            var lines = SystemLogManager.shared.logs.map { $0.exportLine }.filter(matches)
            if lines.isEmpty {
                // 内存为空（刚启动/已清理）时回落读落盘日志尾部
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let logURL = docs.appendingPathComponent("SystemLogs/system_app.log")
                if let data = try? Data(contentsOf: logURL), !data.isEmpty {
                    let slice = data.count > 512 * 1024 ? data.suffix(512 * 1024) : data
                    lines = String(decoding: slice, as: UTF8.self)
                        .components(separatedBy: "\n").filter { !$0.isEmpty && matches($0) }
                }
            }
            return lines.suffix(limit).joined(separator: "\n")

        case "log_files":
            // 沙盒内已知日志文件清单（存在才列）：boot/crash/system
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let candidates = ["container_boot.log", "GnoixGuestCrash.txt", "GnoixLiveProcessCrash.txt",
                              "SystemLogs/system_app.log", "SystemLogs/last_fatal_crash.txt"]
            let fm = FileManager.default
            let rows: [[String: Any]] = candidates.compactMap { rel in
                let url = docs.appendingPathComponent(rel)
                guard let attr = try? fm.attributesOfItem(atPath: url.path) else { return nil }
                return ["path": rel,
                        "sizeBytes": (attr[.size] as? Int64) ?? 0,
                        "modified": (attr[.modificationDate] as? Date).map { ISO8601DateFormatter().string(from: $0) } ?? NSNull()]
            }
            let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted])
            return String(data: data, encoding: .utf8) ?? "[]"


        case "prefs_list", "prefs_get", "prefs_set", "prefs_delete":
            return try executePrefsTool(name: toolName, arguments: arguments)

        case "plist_read", "plist_write":
            return try executePlistTool(name: toolName, arguments: arguments)

        case "sqlite_query":
            return try executeSQLiteQuery(arguments: arguments)

        default:
            throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "未实现的调试工具: \(toolName)"])
        }
    }
    // MARK: - 文件系统工具（fs_*）
    // 安全边界：所有路径只能落在宿主沙盒 Documents 及其子目录内。
    // 基准解析：无 app_id -> Documents；app_id -> 应用 bundle 目录；
    // app_id+data_uuid -> 数据容器目录 Documents/Data/Application/<uuid>。
    // path 相对基准，标准化后必须仍在基准内（拒绝 ../ 与绝对路径逃逸，含符号链接解析）。

    private func fsBaseURL(arguments: [String: Any]) throws -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let appId = arguments["app_id"] as? String, !appId.isEmpty else {
            if let uuid = arguments["data_uuid"] as? String, !uuid.isEmpty {
                // 只给 data_uuid：直接定位数据容器（uuid 必须是合法 UUID，防路径注入）
                guard UUID(uuidString: uuid) != nil else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "data_uuid 不是合法 UUID"])
                }
                return docs.appendingPathComponent("Data/Application/\(uuid)", isDirectory: true)
            }
            return docs
        }
        let cm = GnoixContainerManager.shared
        guard let app = cm.installedApps.first(where: { $0.id == appId || $0.name == appId || $0.folderName == appId || $0.bundleId == appId }) else {
            throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "应用不存在: \(appId)"])
        }
        if let uuid = arguments["data_uuid"] as? String, !uuid.isEmpty {
            guard UUID(uuidString: uuid) != nil,
                  ContainerDataProfileManager.shared.profileRefs(for: app).contains(where: { $0.uuid == uuid }) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "数据容器不存在: \(uuid)"])
            }
            return docs.appendingPathComponent("Data/Application/\(uuid)", isDirectory: true)
        }
        return app.appURL
    }

    private func fsResolve(arguments: [String: Any], pathKey: String = "path") throws -> (base: URL, target: URL) {
        let base = try fsBaseURL(arguments: arguments).standardizedFileURL
        let raw = (arguments[pathKey] as? String) ?? ""
        // 相对路径拼接；绝对路径也按相对处理（去掉前导 /），最终靠前缀校验兜底
        let rel = raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
        let target = rel.isEmpty ? base : base.appendingPathComponent(rel).standardizedFileURL
        // 符号链接逃逸：目标存在时解析真实路径再校验
        let realBase = base.resolvingSymlinksInPath().standardizedFileURL
        let realTarget = target.resolvingSymlinksInPath().standardizedFileURL
        guard realTarget.path == realBase.path || realTarget.path.hasPrefix(realBase.path + "/") else {
            throw NSError(domain: "GnoixMCP", code: 403, userInfo: [NSLocalizedDescriptionKey: "路径越界（只允许基准目录内）: \(raw)"])
        }
        return (base, target)
    }

    private func executeFSTool(name toolName: String, arguments: [String: Any]) throws -> String {
        let fm = FileManager.default
        func json(_ obj: Any) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
            return String(data: data, encoding: .utf8) ?? "{}"
        }
        func entryJSON(_ url: URL) -> [String: Any] {
            let attr = (try? fm.attributesOfItem(atPath: url.path)) ?? [:]
            let isDir = (attr[.type] as? FileAttributeType) == .typeDirectory
            return ["name": url.lastPathComponent, "isDir": isDir,
                    "sizeBytes": isDir ? NSNull() : ((attr[.size] as? Int64) ?? 0),
                    "modified": (attr[.modificationDate] as? Date).map { ISO8601DateFormatter().string(from: $0) } ?? NSNull()]
        }

        switch toolName {
        case "fs_list":
            let (base, target) = try fsResolve(arguments: arguments)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: target.path, isDirectory: &isDir) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "目录不存在: \(target.path)"])
            }
            guard isDir.boolValue else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "不是目录: \(target.path)（文件请用 fs_stat/fs_read）"])
            }
            let names = (try fm.contentsOfDirectory(atPath: target.path)).sorted()
            let limit = min(max(arguments["limit"] as? Int ?? 500, 1), 5000)
            return try json(["base": base.path, "path": target.path,
                             "total": names.count, "truncated": names.count > limit,
                             "entries": names.prefix(limit).map { entryJSON(target.appendingPathComponent($0)) }])

        case "fs_stat":
            let (_, target) = try fsResolve(arguments: arguments)
            guard fm.fileExists(atPath: target.path) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "不存在: \(target.path)"])
            }
            var row = entryJSON(target)
            row["path"] = target.path
            return try json(row)

        case "fs_read":
            let (_, target) = try fsResolve(arguments: arguments)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: target.path, isDirectory: &isDir), !isDir.boolValue else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "文件不存在或为目录: \(target.path)"])
            }
            let size = ((try? fm.attributesOfItem(atPath: target.path))?[.size] as? Int64) ?? 0
            let offset = max(arguments["offset"] as? Int ?? 0, 0)
            let limit = min(max(arguments["limit"] as? Int ?? 256 * 1024, 1), 1024 * 1024)
            guard offset <= size else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "offset 超出文件大小 \(size)"])
            }
            let handle = try FileHandle(forReadingFrom: target)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            let chunk = handle.readData(ofLength: limit)
            let truncated = offset + chunk.count < Int(size)
            // UTF-8 可解且无 NUL 视为文本，否则 base64
            let isText = !chunk.contains(0) && String(data: chunk, encoding: .utf8) != nil
            return try json(["path": target.path, "sizeBytes": size, "offset": offset,
                             "returnedBytes": chunk.count, "truncated": truncated,
                             "encoding": isText ? "utf8" : "base64",
                             "content": isText ? String(decoding: chunk, as: UTF8.self) : chunk.base64EncodedString()])

        case "fs_write":
            let (_, target) = try fsResolve(arguments: arguments)
            guard target.lastPathComponent != "" else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "fs_write 需要 path 指向文件"])
            }
            let data: Data
            if let b64 = arguments["base64"] as? String {
                guard let decoded = Data(base64Encoded: b64) else {
                    throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "base64 解码失败"])
                }
                data = decoded
            } else if let content = arguments["content"] as? String {
                data = Data(content.utf8)
            } else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "需要 content 或 base64"])
            }
            guard data.count <= 8 * 1024 * 1024 else {
                throw NSError(domain: "GnoixMCP", code: 413, userInfo: [NSLocalizedDescriptionKey: "单次写入上限 8MB"])
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (arguments["append"] as? Bool) == true, fm.fileExists(atPath: target.path) {
                let handle = try FileHandle(forWritingTo: target)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: target, options: .atomic)
            }
            let size = ((try? fm.attributesOfItem(atPath: target.path))?[.size] as? Int64) ?? 0
            return try json(["path": target.path, "writtenBytes": data.count, "sizeBytes": size])

        case "fs_delete":
            let (base, target) = try fsResolve(arguments: arguments)
            guard target.path != base.path else {
                throw NSError(domain: "GnoixMCP", code: 403, userInfo: [NSLocalizedDescriptionKey: "拒绝删除基准目录本身"])
            }
            guard fm.fileExists(atPath: target.path) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "不存在: \(target.path)"])
            }
            try fm.removeItem(at: target)
            return "已删除: \(target.path)"

        case "fs_mkdir":
            let (_, target) = try fsResolve(arguments: arguments)
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            return "目录已就绪: \(target.path)"

        case "fs_move":
            guard let fromRaw = arguments["from"] as? String, let toRaw = arguments["to"] as? String else {
                throw NSError(domain: "GnoixMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "fs_move 需要 from 与 to"])
            }
            var fromArgs = arguments; fromArgs["path"] = fromRaw
            var toArgs = arguments; toArgs["path"] = toRaw
            let (base, from) = try fsResolve(arguments: fromArgs)
            let (_, to) = try fsResolve(arguments: toArgs)
            guard from.path != base.path, to.path != base.path else {
                throw NSError(domain: "GnoixMCP", code: 403, userInfo: [NSLocalizedDescriptionKey: "拒绝移动基准目录本身"])
            }
            guard fm.fileExists(atPath: from.path) else {
                throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "源不存在: \(from.path)"])
            }
            if fm.fileExists(atPath: to.path) {
                guard (arguments["overwrite"] as? Bool) == true else {
                    throw NSError(domain: "GnoixMCP", code: 409, userInfo: [NSLocalizedDescriptionKey: "目标已存在（overwrite=true 可覆盖）: \(to.path)"])
                }
                try fm.removeItem(at: to)
            }
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: from, to: to)
            return "已移动: \(from.path) -> \(to.path)"

        default:
            throw NSError(domain: "GnoixMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "未实现的调试工具: \(toolName)"])
        }
    }

    // MARK: - 通用辅助（JSON 安全转换 / 应用与容器解析）

    private func bridgeJSON(_ obj: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private func bridgeError(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "GnoixMCP", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// plist 值 -> JSON 安全值：Data/Date 用标记字典，超限截断并标注。
    private func jsonSafeValue(_ value: Any, depth: Int = 0) -> Any {
        if depth > 32 { return ["__truncated": "depth>32"] }
        switch value {
        case is NSNull:
            return NSNull()
        case let s as String:
            return s.count > 100_000 ? String(s.prefix(100_000)) + "…[truncated]" : s
        case let n as NSNumber:
            // Bool 以 __NSCFBoolean 形式出现，JSONSerialization 会正确输出 true/false
            return n.doubleValue.isFinite ? n : String(describing: n)
        case let d as Date:
            return ["__date": ISO8601DateFormatter().string(from: d)]
        case let data as Data:
            let cap = 256 * 1024
            var out: [String: Any] = [
                "__data_base64": data.prefix(cap).base64EncodedString(),
                "sizeBytes": data.count
            ]
            if data.count > cap { out["truncated"] = true }
            return out
        case let arr as [Any]:
            let cap = 2000
            var out = arr.prefix(cap).map { jsonSafeValue($0, depth: depth + 1) }
            if arr.count > cap { out.append(["__truncated_total": arr.count]) }
            return out
        case let dict as [String: Any]:
            let cap = 2000
            var out: [String: Any] = [:]
            for key in dict.keys.sorted().prefix(cap) {
                out[key] = jsonSafeValue(dict[key] ?? NSNull(), depth: depth + 1)
            }
            if dict.count > cap { out["__gnoix_truncated_total"] = dict.count }
            return out
        default:
            return String(describing: value)
        }
    }

    /// JSON 值 -> plist 可写值（仅 String/Number/Bool/Array/Dict；null 由调用方处理为删除）。
    private func plistValue(fromJSON value: Any) throws -> Any {
        switch value {
        case let s as String:
            return s
        case let n as NSNumber:
            guard n.doubleValue.isFinite else { throw bridgeError(400, "数值不是有限数，无法写入 plist") }
            return n
        case let arr as [Any]:
            return try arr.map { try plistValue(fromJSON: $0) }
        case let dict as [String: Any]:
            var out: [String: Any] = [:]
            for (k, v) in dict { out[k] = try plistValue(fromJSON: v) }
            return out
        default:
            throw bridgeError(400, "value 类型不支持（仅 JSON 的 string/number/bool/array/object/null）")
        }
    }

    private func resolveApp(arguments: [String: Any]) throws -> ContainerAppItem {
        guard let appId = arguments["app_id"] as? String, !appId.isEmpty,
              let app = GnoixContainerManager.shared.installedApps.first(where: {
                  $0.id == appId || $0.name == appId || $0.folderName == appId || $0.bundleId == appId
              }) else {
            throw bridgeError(404, "应用不存在: \(arguments["app_id"] ?? "")")
        }
        return app
    }

    /// data_uuid 缺省为应用默认容器；显式给出时校验格式与归属。
    private func resolveContainerUUID(app: ContainerAppItem, arguments: [String: Any]) throws -> String {
        guard let uuid = arguments["data_uuid"] as? String, !uuid.isEmpty else {
            guard !app.dataUUID.isEmpty else { throw bridgeError(404, "应用「\(app.name)」没有默认数据容器") }
            return app.dataUUID
        }
        guard UUID(uuidString: uuid) != nil else { throw bridgeError(400, "data_uuid 不是合法 UUID") }
        guard uuid == app.dataUUID
                || ContainerDataProfileManager.shared.profileRefs(for: app).contains(where: { $0.uuid == uuid }) else {
            throw bridgeError(404, "数据容器不存在或不属于该应用: \(uuid)")
        }
        return uuid
    }

    private func dataContainerURL(uuid: String) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Data/Application/\(uuid)", isDirectory: true)
    }

    // MARK: - 客态偏好（prefs_*）
    // 直接读写客态数据容器 Library/Preferences/<domain>.plist（二进制 plist，原子写）。
    // 注意：客态运行中其偏好缓存可能在退出时覆盖外部修改，建议先停客态再写。

    private func prefsFileURL(app: ContainerAppItem, uuid: String, arguments: [String: Any]) throws -> (domain: String, url: URL) {
        let domain = (arguments["domain"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let resolved = domain.isEmpty ? app.bundleId : domain
        guard !resolved.contains("/"), !resolved.contains("\0"), resolved != ".", resolved != ".." else {
            throw bridgeError(400, "domain 不合法: \(resolved)")
        }
        let url = dataContainerURL(uuid: uuid)
            .appendingPathComponent("Library/Preferences", isDirectory: true)
            .appendingPathComponent("\(resolved).plist")
        return (resolved, url)
    }

    private func readPrefsDict(at url: URL) throws -> (dict: [String: Any], exists: Bool) {
        guard FileManager.default.fileExists(atPath: url.path) else { return ([:], false) }
        let data = try Data(contentsOf: url)
        guard let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else {
            throw bridgeError(422, "偏好文件不是字典 plist: \(url.path)")
        }
        return (dict, true)
    }

    private func writePrefsDict(_ dict: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        try data.write(to: url, options: .atomic)
    }

    private func executePrefsTool(name toolName: String, arguments: [String: Any]) throws -> String {
        let app = try resolveApp(arguments: arguments)
        let uuid = try resolveContainerUUID(app: app, arguments: arguments)
        let (domain, url) = try prefsFileURL(app: app, uuid: uuid, arguments: arguments)
        var (dict, exists) = try readPrefsDict(at: url)
        var result: [String: Any] = [
            "app_id": app.id, "app_name": app.name, "dataUUID": uuid,
            "domain": domain, "path": url.path, "fileExists": exists
        ]
        if !exists { result["note"] = "偏好文件不存在，按空字典处理（prefs_set 时创建）" }

        switch toolName {
        case "prefs_list":
            result["count"] = dict.count
            result["prefs"] = jsonSafeValue(dict)
        case "prefs_get":
            guard let key = arguments["key"] as? String, !key.isEmpty else {
                throw bridgeError(400, "prefs_get 需要 key")
            }
            result["key"] = key
            result["exists"] = dict[key] != nil
            result["value"] = dict[key].map { jsonSafeValue($0) } ?? NSNull()
        case "prefs_set":
            guard let key = arguments["key"] as? String, !key.isEmpty else {
                throw bridgeError(400, "prefs_set 需要 key")
            }
            guard let raw = arguments["value"] else {
                throw bridgeError(400, "prefs_set 需要 value（null 表示删除该键）")
            }
            if raw is NSNull {
                result["existed"] = dict.removeValue(forKey: key) != nil
                result["deleted"] = true
            } else {
                dict[key] = try plistValue(fromJSON: raw)
                result["value"] = jsonSafeValue(dict[key] ?? NSNull())
            }
            try writePrefsDict(dict, to: url)
            result["key"] = key
            result["fileExists"] = true
            result["note"] = "已原子写回二进制 plist；客态运行中可能被其偏好缓存覆盖，建议停客态后修改"
        case "prefs_delete":
            guard let key = arguments["key"] as? String, !key.isEmpty else {
                throw bridgeError(400, "prefs_delete 需要 key")
            }
            result["key"] = key
            result["existed"] = dict.removeValue(forKey: key) != nil
            if exists { try writePrefsDict(dict, to: url) }
            result["note"] = "客态运行中可能被其偏好缓存覆盖，建议停客态后修改"
        default:
            throw bridgeError(404, "未实现的调试工具: \(toolName)")
        }
        return try bridgeJSON(result)
    }

    // MARK: - plist 读写（plist_read / plist_write）
    // 路径经 fsResolve 约束在基准目录内；keypath 点分隔，数字分量索引数组（键名含点不支持）。

    private func plistKeypathComponents(_ arguments: [String: Any]) -> [String] {
        guard let kp = arguments["keypath"] as? String, !kp.isEmpty else { return [] }
        return kp.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    }

    private func plistValueAtKeypath(_ root: Any, components: [String]) throws -> Any {
        var current: Any = root
        for comp in components {
            if let dict = current as? [String: Any] {
                guard let next = dict[comp] else { throw bridgeError(404, "keypath 不存在，分量: \(comp)") }
                current = next
            } else if let arr = current as? [Any] {
                guard let idx = Int(comp), idx >= 0, idx < arr.count else {
                    throw bridgeError(404, "keypath 数组索引越界或非数字: \(comp)（长度 \(arr.count)）")
                }
                current = arr[idx]
            } else {
                throw bridgeError(422, "keypath 途经标量值，无法继续下钻，分量: \(comp)")
            }
        }
        return current
    }

    /// 递归设值：newValue 为 nil 表示删除；中间层缺失时创建字典；途经标量抛 422。
    private func plistSetting(_ current: Any?, components: ArraySlice<String>, newValue: Any?) throws -> Any? {
        guard let head = components.first else { return newValue }
        let rest = components.dropFirst()
        if let arr = current as? [Any] {
            guard let idx = Int(head), idx >= 0 else {
                throw bridgeError(400, "keypath 对数组需要数字索引，分量: \(head)")
            }
            var copy = arr
            if idx < copy.count {
                if let updated = try plistSetting(copy[idx], components: rest, newValue: newValue) {
                    copy[idx] = updated
                } else {
                    copy.remove(at: idx)
                }
            } else if idx == copy.count, newValue != nil {
                guard let updated = try plistSetting(nil, components: rest, newValue: newValue) else {
                    throw bridgeError(400, "无法在数组末尾追加空值")
                }
                copy.append(updated)
            } else {
                throw bridgeError(404, "keypath 数组索引越界: \(head)（长度 \(arr.count)）")
            }
            return copy
        }
        if current == nil || current is [String: Any] {
            var dict = (current as? [String: Any]) ?? [:]
            if let updated = try plistSetting(dict[head], components: rest, newValue: newValue) {
                dict[head] = updated
            } else {
                dict.removeValue(forKey: head)
            }
            return dict
        }
        throw bridgeError(422, "keypath 途经标量值，无法继续下钻，分量: \(head)")
    }

    private func executePlistTool(name toolName: String, arguments: [String: Any]) throws -> String {
        guard let rawPath = arguments["path"] as? String, !rawPath.isEmpty else {
            throw bridgeError(400, "\(toolName) 需要 path")
        }
        let (_, target) = try fsResolve(arguments: arguments)
        let components = plistKeypathComponents(arguments)
        if components.contains(where: { $0.isEmpty }) {
            throw bridgeError(400, "keypath 分量不能为空")
        }
        let fm = FileManager.default

        if toolName == "plist_read" {
            guard fm.fileExists(atPath: target.path) else {
                throw bridgeError(404, "文件不存在: \(target.path)")
            }
            let data = try Data(contentsOf: target)
            let root: Any
            do {
                root = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            } catch {
                throw bridgeError(422, "不是合法 plist: \(target.path)（\(error.localizedDescription)）")
            }
            let value = components.isEmpty ? root : try plistValueAtKeypath(root, components: components)
            var result: [String: Any] = ["path": target.path, "value": jsonSafeValue(value)]
            if !components.isEmpty { result["keypath"] = components.joined(separator: ".") }
            return try bridgeJSON(result)
        }

        // plist_write
        guard !components.isEmpty else { throw bridgeError(400, "plist_write 需要 keypath") }
        guard arguments["value"] != nil else {
            throw bridgeError(400, "plist_write 需要 value（null 表示删除该键/元素）")
        }
        let rawValue = arguments["value"] ?? NSNull()
        let newValue: Any? = rawValue is NSNull ? nil : try plistValue(fromJSON: rawValue)

        let fileExists = fm.fileExists(atPath: target.path)
        var root: Any = [String: Any]()
        if fileExists {
            let data = try Data(contentsOf: target)
            do {
                root = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            } catch {
                throw bridgeError(422, "现有文件不是合法 plist，拒绝覆盖: \(target.path)")
            }
            guard root is [String: Any] || root is [Any] else {
                throw bridgeError(422, "plist 根不是字典/数组，无法按 keypath 写入: \(target.path)")
            }
        }
        let existed = (try? plistValueAtKeypath(root, components: components)) != nil
        guard let updatedRoot = try plistSetting(root, components: ArraySlice(components), newValue: newValue) else {
            throw bridgeError(500, "写入后根为空，拒绝落盘")
        }
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let out = try PropertyListSerialization.data(fromPropertyList: updatedRoot, format: .binary, options: 0)
        try out.write(to: target, options: .atomic)
        return try bridgeJSON([
            "path": target.path,
            "keypath": components.joined(separator: "."),
            "createdFile": !fileExists,
            "existed": existed,
            "deleted": newValue == nil,
            "format": "binary"
        ])
    }

    // MARK: - SQLite 只读查询（sqlite_query）
    // SQLITE_OPEN_READONLY 直开（WAL 库需 -wal 可读，否则打开/查询会报错并透传 sqlite 错误）。
    // 仅允许单条 SELECT / PRAGMA（无赋值）/ WITH...SELECT；分号（尾随除外）一律拒绝，
    // 因此字符串字面量内含分号的查询也会被拒（严格优先）。

    private func executeSQLiteQuery(arguments: [String: Any]) throws -> String {
        guard let rawPath = arguments["path"] as? String, !rawPath.isEmpty else {
            throw bridgeError(400, "sqlite_query 需要 path")
        }
        guard let sqlRaw = arguments["sql"] as? String else {
            throw bridgeError(400, "sqlite_query 需要 sql")
        }
        var sql = sqlRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        while sql.hasSuffix(";") { sql = String(sql.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !sql.isEmpty else { throw bridgeError(400, "sql 为空") }
        guard !sql.contains(";") else {
            throw bridgeError(400, "只允许单条语句（检测到分号；字面量内分号同样拒绝）")
        }
        let tokens = sql.uppercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard let first = tokens.first else { throw bridgeError(400, "sql 为空") }
        switch first {
        case "SELECT":
            break
        case "PRAGMA":
            guard !sql.contains("=") else { throw bridgeError(400, "PRAGMA 赋值形式不允许（只读）") }
        case "WITH":
            let forbidden: Set<String> = ["INSERT", "UPDATE", "DELETE", "REPLACE", "DROP", "ALTER", "CREATE", "ATTACH", "DETACH", "VACUUM", "REINDEX"]
            guard tokens.contains("SELECT"), forbidden.isDisjoint(with: tokens) else {
                throw bridgeError(400, "WITH 只允许以 SELECT 结尾的只读查询")
            }
        default:
            throw bridgeError(400, "只允许 SELECT / PRAGMA / WITH...SELECT，收到: \(first)")
        }

        let (_, target) = try fsResolve(arguments: arguments)
        guard FileManager.default.fileExists(atPath: target.path) else {
            throw bridgeError(404, "数据库文件不存在: \(target.path)")
        }
        let limit = min(max(arguments["limit"] as? Int ?? 500, 1), 5000)

        var db: OpaquePointer?
        let openRC = sqlite3_open_v2(target.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard openRC == SQLITE_OK, let db else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open rc=\(openRC)"
            if let db { sqlite3_close(db) }
            throw bridgeError(422, "打开数据库失败（只读）: \(msg)")
        }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        var tail: UnsafePointer<CChar>?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, &tail)
        guard prepRC == SQLITE_OK, let stmt else {
            throw bridgeError(422, "SQL 预编译失败: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        if let tail, !String(cString: tail).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw bridgeError(400, "只允许单条语句")
        }

        let colCount = Int(sqlite3_column_count(stmt))
        var columns: [[String: Any]] = []
        for i in 0..<colCount {
            let name = sqlite3_column_name(stmt, Int32(i)).map { String(cString: $0) } ?? "col\(i)"
            let decl = sqlite3_column_decltype(stmt, Int32(i)).map { String(cString: $0) }
            columns.append(["name": name, "declaredType": decl ?? NSNull()])
        }

        var rows: [[Any]] = []
        var truncated = false
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw bridgeError(422, "SQL 执行失败: \(String(cString: sqlite3_errmsg(db)))")
            }
            if rows.count >= limit { truncated = true; break }
            var row: [Any] = []
            for i in 0..<colCount {
                let idx = Int32(i)
                switch sqlite3_column_type(stmt, idx) {
                case SQLITE_INTEGER:
                    row.append(sqlite3_column_int64(stmt, idx))
                case SQLITE_FLOAT:
                    let v = sqlite3_column_double(stmt, idx)
                    row.append(v.isFinite ? v : NSNull())
                case SQLITE_TEXT:
                    let count = Int(sqlite3_column_bytes(stmt, idx))
                    if let ptr = sqlite3_column_text(stmt, idx), count > 0 {
                        row.append(String(decoding: UnsafeBufferPointer(start: ptr, count: count), as: UTF8.self))
                    } else {
                        row.append("")
                    }
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(stmt, idx))
                    let cap = 256 * 1024
                    var blob: [String: Any] = ["sizeBytes": count]
                    if let ptr = sqlite3_column_blob(stmt, idx), count > 0 {
                        blob["__blob_base64"] = Data(bytes: ptr, count: min(count, cap)).base64EncodedString()
                    } else {
                        blob["__blob_base64"] = ""
                    }
                    if count > cap { blob["truncated"] = true }
                    row.append(blob)
                default: // SQLITE_NULL
                    row.append(NSNull())
                }
            }
            rows.append(row)
        }

        return try bridgeJSON([
            "path": target.path,
            "columns": columns,
            "rowCount": rows.count,
            "truncated": truncated,
            "limit": limit,
            "rows": rows
        ])
    }

}

// MARK: - MCP 控制面板动态弹窗容器

struct GnoixMCPHostSheetContainer: View {
    @ObservedObject private var mcpRegistry = GnoixMCPRegistry.shared

    var body: some View {
        if mcpRegistry.isPluginLoaded,
           let controlView = mcpRegistry.makeControlView() {
            controlView
        } else {
            GnoixMCPPluginUnavailableSheet()
        }
    }
}

private struct GnoixMCPPluginUnavailableSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var isWorking: Bool = false
    @State private var statusMessage: String? = nil
    @State private var errorMessage: String? = nil

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "terminal.fill")
                            .font(.system(size: 28))
                            .foregroundColor(.teal)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("AI 远程调试插件 (MCP)")
                                .font(.headline)
                            Text("MCP 调试服务已拆分为独立按需插件，支持 Claude Desktop / Cursor / Antigravity 远程排查沙盒应用与 Dylib，宿主保持轻纯净。")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 6)

                    Button {
                        installMCPPluginFromStoreOrEnableLocal()
                    } label: {
                        HStack(spacing: 8) {
                            if isWorking {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.down.circle.fill")
                            }
                            Text(isWorking ? "正在安装..." : "一键安装远程调试插件")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isWorking)

                    if let statusMessage, !statusMessage.isEmpty {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    if let errorMessage, !errorMessage.isEmpty {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                } header: {
                    Text("按需安装")
                }

                Section("手动导入 / 更多") {
                    Button {
                        pickLocalMCPPlugin()
                    } label: {
                        Label("导入本地 .gnoixplugin 插件包", systemImage: "doc.badge.plus")
                    }
                    .disabled(isWorking)

                    Button {
                        dismiss()
                        NotificationCenter.default.post(name: NSNotification.Name("SwitchToSettingsTab"), object: nil)
                    } label: {
                        Label("前往设置 → 插件管理", systemImage: "puzzlepiece.extension")
                    }
                }
            }
            .navigationTitle("AI 插件调试 (MCP)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func installMCPPluginFromStoreOrEnableLocal() {
        isWorking = true
        statusMessage = "正在检查本地插件状态..."
        errorMessage = nil

        Task { @MainActor in
            defer { isWorking = false }

            // 1. 本地已安装但未启用时直接启用并热加载
            ModulePluginLoader.shared.refreshDiscoveredRecords()
            if ModulePluginLoader.shared.records.contains(where: { $0.id.lowercased() == GnoixMCPRegistry.pluginID }) {
                statusMessage = "正在启用已安装的远程调试插件..."
                ModulePluginLoader.shared.setPluginEnabled(true, id: GnoixMCPRegistry.pluginID)
                _ = ModulePluginLoader.shared.loadAll()
                if GnoixMCPRegistry.shared.isPluginLoaded {
                    statusMessage = "远程调试插件已就绪"
                    return
                }
                errorMessage = "插件已启用，重启应用后生效。"
                return
            }

            // 2. 从已订阅的插件源检索并经 SHA-256 校验安装
            statusMessage = "正在从插件源检索远程调试插件..."
            await PluginStoreService.shared.refreshCatalog(force: true)
            guard let item = PluginStoreService.shared.items.first(where: { $0.id.lowercased() == GnoixMCPRegistry.pluginID }) else {
                statusMessage = nil
                errorMessage = "插件源中暂未上架「远程调试 (MCP)」插件，可先点击下方导入本地 .gnoixplugin 文件。"
                return
            }

            do {
                statusMessage = "正在下载并校验远程调试插件..."
                _ = try await PluginStoreService.shared.install(item: item)
                _ = ModulePluginLoader.shared.loadAll()
                if GnoixMCPRegistry.shared.isPluginLoaded {
                    statusMessage = "远程调试插件已安装并就绪"
                } else {
                    statusMessage = "插件已安装，重启应用后生效。"
                }
            } catch {
                statusMessage = nil
                errorMessage = "安装失败：\(error.localizedDescription)"
            }
        }
    }

    private func pickLocalMCPPlugin() {
        statusMessage = nil
        errorMessage = nil
        var types: [UTType] = []
        if let custom = UTType(filenameExtension: "gnoixplugin") { types.append(custom) }
        types.append(.zip)
        types.append(.data)
        DocumentPickerHelper.pickDocument(contentTypes: types, asCopy: true) { url in
            Task { @MainActor in
                do {
                    let manifest = try ModulePluginLoader.shared.installPlugin(
                        from: url,
                        expectedID: GnoixMCPRegistry.pluginID
                    )
                    _ = ModulePluginLoader.shared.loadAll()
                    statusMessage = "已安装 \(manifest.name) v\(manifest.version)"
                    errorMessage = nil
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
