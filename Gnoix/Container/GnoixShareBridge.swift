//
//  GnoixShareBridge.swift
//  Gnoix
//
//  宿主与 GnoixShareExtension 的共享桥：
//  - App Group 内写入可分享应用快照与图标，供扩展在系统分享面板内直接展示应用选择器（对齐 LC ShareExtension）
//  - 写入宿主 Documents 的 security-scoped bookmark，供扩展在无快照时按 LC 方式直读容器目录
//  - 接收扩展生成的“直接启动请求”，冷启动时由 main.m 消费，热启动时由宿主消费，跳过宿主首页直启目标应用
//

import Foundation
import UIKit

struct GnoixShareBridgeApp: Codable {
    let id: String
    let name: String
    let folderName: String
    let bundleId: String
    let dataUUID: String
    let iconFileName: String?
    let urlSchemes: [String]
}

struct GnoixShareBridgeSnapshot: Codable {
    let version: Int
    let updatedAt: Date
    let apps: [GnoixShareBridgeApp]
}

struct GnoixShareLaunchRequest: Codable {
    let folderName: String
    let dataUUID: String
    let openURL: String?
    let fileBookmark: String?
    let requestID: String
    let timestamp: Double
}

struct GnoixHostOpenRequest: Codable {
    let fileBookmark: String?
    let payloadURL: String?
    let fileName: String?
    let requestID: String
    let timestamp: Double
}

enum GnoixHostOpenPayload {
    case file(URL)
    case url(URL)
    case none
}

enum GnoixShareBridge {
    private static let publishQueue = DispatchQueue(label: "cn.oily.gnoix.sharebridge.publish", qos: .utility)
    static let snapshotFileName = "GnoixShareApps.json"
    static let iconsDirectoryName = "GnoixShareIcons"
    static let requestFileName = "GnoixLaunchRequest.json"
    static let hostOpenRequestFileName = "GnoixHostOpenRequest.json"
    static let docsBookmarkFileName = "GnoixShareDocsBookmark.data"
    static let bookmarkDefaultsKey = "GnoixShareDocsBookmark"

    private static let fallbackGroupIDs = [
        "group.cn.oily.gnoix.lcdata",
        "group.cn.oily.gnoix",
        "group.cn.oily.Gnoix",
        "group.com.kdt.livecontainer.shared"
    ]
    private static var retainedHostOpenURLs: [URL] = []

    // MARK: - App Group 发现

    /// 解析宿主内嵌描述文件声明的 App Groups（与 Widget 共用同一来源）
    private static func profileAppGroups() -> [String] {
        var candidates: [URL] = []
        if let u = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") {
            candidates.append(u)
        }
        let bundleURL = Bundle.main.bundleURL
        candidates.append(bundleURL.appendingPathComponent("embedded.mobileprovision"))
        candidates.append(bundleURL.deletingLastPathComponent().appendingPathComponent("embedded.mobileprovision"))
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let start = data.range(of: Data("<?xml".utf8)),
                  let end = data.range(of: Data("</plist>".utf8), options: .backwards, in: start.lowerBound..<data.count) else { continue }
            let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
            if let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
               let entitlements = plist["Entitlements"] as? [String: Any],
               let groups = entitlements["com.apple.security.application-groups"] as? [String] {
                if !groups.isEmpty { return groups }
            }
        }
        return []
    }

    private static func secTaskAppGroups() -> [String] {
        typealias SecTaskRef = CFTypeRef
        typealias CreateFn = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
        typealias CopyFn = @convention(c) (CFTypeRef?, CFString, UnsafeMutablePointer<CFError?>?) -> Unmanaged<CFTypeRef>?
        let handle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let createSym = dlsym(handle, "SecTaskCreateFromSelf"),
              let copySym = dlsym(handle, "SecTaskCopyValueForEntitlement") else { return [] }
        let createFn = unsafeBitCast(createSym, to: CreateFn.self)
        let copyFn = unsafeBitCast(copySym, to: CopyFn.self)
        guard let task = createFn(nil)?.takeRetainedValue() else { return [] }
        defer { _ = task }
        guard let value = copyFn(task, "com.apple.security.application-groups" as CFString, nil)?.takeRetainedValue(),
              CFGetTypeID(value) == CFArrayGetTypeID() else { return [] }
        return ((value as? [Any]) ?? []).compactMap { $0 as? String }
    }

    private static func candidateGroupIDs() -> [String] {
        var ids: [String] = []
        func append(_ id: String) {
            guard !id.isEmpty, !ids.contains(id) else { return }
            ids.append(id)
        }
        profileAppGroups().forEach(append)
        secTaskAppGroups().forEach(append)
        if let hostID = Bundle.main.bundleIdentifier, !hostID.isEmpty {
            append("group.\(hostID)")
            let parts = hostID.split(separator: ".").map(String.init)
            if parts.count >= 2 {
                let last = parts.last ?? ""
                let base = parts.dropLast().joined(separator: ".")
                append("group.\(base)")
                if last.count == 10 {
                    append("group.\(base).\(last.lowercased())")
                }
            }
        }
        fallbackGroupIDs.forEach(append)
        return ids
    }

    /// 所有当前进程有权访问的 App Group (id, containerURL)
    static func accessibleGroupContainers() -> [(id: String, url: URL)] {
        var seenPaths = Set<String>()
        var result: [(String, URL)] = []
        for gid in candidateGroupIDs() {
            guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: gid) else { continue }
            let path = url.standardizedFileURL.path
            if seenPaths.insert(path).inserted {
                result.append((gid, url))
            }
        }
        for url in GnoixWidgetShared.accessibleContainerURLs {
            let path = url.standardizedFileURL.path
            if seenPaths.insert(path).inserted {
                result.append((url.lastPathComponent, url))
            }
        }
        return result
    }

    // MARK: - 发布应用快照到 App Group

    /// 主线程只抓取不可变应用列表，Info.plist / 图标 / App Group 写盘全部移交串行后台队列，
    /// 避免冷启动和切回前台时同步 I/O 卡住首帧甚至触发看门狗。
    @MainActor
    static func publishCurrent() {
        let apps = GnoixContainerManager.shared.installedApps
        publishQueue.async {
            publish(apps: apps)
        }
    }

    static func publish(apps: [ContainerAppItem]) {
        let containers = accessibleGroupContainers()
        guard !containers.isEmpty else {
            NSLog("[GnoixShareBridge] ⚠️ 未找到可访问 App Group 容器，跳过分享列表同步 (apps=%lu)", apps.count)
            return
        }
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
        let bookmarkData: Data? = docs.flatMap { url in
            try? url.bookmarkData(options: URL.BookmarkCreationOptions(rawValue: 1 << 11),
                                  includingResourceValuesForKeys: nil,
                                  relativeTo: nil)
        }

        var entries: [GnoixShareBridgeApp] = []
        entries.reserveCapacity(apps.count)
        for app in apps {
            let infoURL = app.appURL.appendingPathComponent("Info.plist")
            let info = (NSDictionary(contentsOf: infoURL) as? [String: Any]) ?? [:]
            let urlSchemes: [String] = ((info["CFBundleURLTypes"] as? [[String: Any]]) ?? [])
                .flatMap { ($0["CFBundleURLSchemes"] as? [String]) ?? [] }
            entries.append(GnoixShareBridgeApp(
                id: app.id,
                name: app.name,
                folderName: app.folderName,
                bundleId: app.bundleId,
                dataUUID: app.dataUUID,
                iconFileName: app.folderName + ".png",
                urlSchemes: urlSchemes
            ))
        }

        let snapshot = GnoixShareBridgeSnapshot(version: 1, updatedAt: Date(), apps: entries)
        guard let json = try? JSONEncoder().encode(snapshot) else { return }

        for (gid, container) in containers {
            // 1. JSON 快照
            let snapshotURL = container.appendingPathComponent(snapshotFileName)
            do {
                try json.write(to: snapshotURL, options: [.atomic])
            } catch {
                NSLog("[GnoixShareBridge] ⚠️ 写入分享快照失败 group=%@ err=%@", gid, error.localizedDescription)
            }

            // 2. 图标目录
            let iconsDir = container.appendingPathComponent(iconsDirectoryName, isDirectory: true)
            try? fm.createDirectory(at: iconsDir, withIntermediateDirectories: true)
            var validIconNames = Set<String>()
            for (idx, app) in apps.enumerated() {
                guard idx < entries.count, let icon = app.iconImage, let iconName = entries[idx].iconFileName else { continue }
                validIconNames.insert(iconName)
                let iconURL = iconsDir.appendingPathComponent(iconName)
                if !fm.fileExists(atPath: iconURL.path) {
                    if let data = renderShareIcon(icon) {
                        try? data.write(to: iconURL, options: [.atomic])
                    }
                }
            }
            if let files = try? fm.contentsOfDirectory(at: iconsDir, includingPropertiesForKeys: nil) {
                for file in files where !validIconNames.contains(file.lastPathComponent) {
                    try? fm.removeItem(at: file)
                }
            }

            // 3. security-scoped bookmark（LC ShareExtension 同款：扩展可据此直接读取宿主 Documents）
            if let bookmarkData {
                try? bookmarkData.write(to: container.appendingPathComponent(docsBookmarkFileName), options: [.atomic])
                UserDefaults(suiteName: gid)?.set(bookmarkData, forKey: bookmarkDefaultsKey)
            }
        }
        NSLog("[GnoixShareBridge] 📤 已同步分享应用快照: apps=%lu containers=%lu", entries.count, containers.count)
    }

    private static func renderShareIcon(_ image: UIImage) -> Data? {
        let side: CGFloat = 120
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return rendered.pngData()
    }

    // MARK: - 分享启动请求（热启动宿主消费）

    private static func accessibleRequestURLs() -> [(String, URL)] {
        accessibleGroupContainers().map { ($0.id, $0.url.appendingPathComponent(requestFileName)) }
    }

    /// 删除所有待消费请求（宿主热启动已完成或发现过期时调用）
    static func clearLaunchRequests() {
        for (_, url) in accessibleRequestURLs() {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 读取并消费扩展写入的启动请求；仅接受 8 秒内的新请求，避免陈旧文件误触发
    static func consumeLaunchRequest() -> GnoixShareLaunchRequest? {
        let fm = FileManager.default
        let now = Date().timeIntervalSince1970
        let urls = accessibleRequestURLs()
        var found: GnoixShareLaunchRequest?
        for (_, url) in urls {
            guard let data = try? Data(contentsOf: url),
                  let req = try? JSONDecoder().decode(GnoixShareLaunchRequest.self, from: data) else {
                try? fm.removeItem(at: url)
                continue
            }
            if now - req.timestamp <= 8.0 && req.timestamp <= now + 5.0, found == nil {
                found = req
            }
            try? fm.removeItem(at: url)
        }
        if let found {
            // 供经典单开客态 UIKit+GuestHooks 的 resolveLaunchExtensionFileBookmark 读取并授予文件访问权限
            let bookmark = found.fileBookmark.flatMap { Data(base64Encoded: $0) } ?? pendingFileBookmarkData()
            if let bookmark, !bookmark.isEmpty {
                UserDefaults.standard.set(bookmark, forKey: "LCLaunchExtensionFileBookmark")
                UserDefaults.standard.synchronize()
            }
        }
        return found
    }

    /// 读取并消费分享扩展「用 Gnoix 打开」请求，兼容文件与 URL（如插件、配置、链接、空附件唤醒）。
    static func consumeHostOpenRequest(requestID: String?) -> GnoixHostOpenPayload {
        let fm = FileManager.default
        let now = Date().timeIntervalSince1970
        let containers = accessibleGroupContainers()
        var request: GnoixHostOpenRequest?
        var matchedRequestURL: URL?

        for (_, container) in containers {
            let reqURL = container.appendingPathComponent(hostOpenRequestFileName)
            guard fm.fileExists(atPath: reqURL.path) else { continue }
            guard let data = try? Data(contentsOf: reqURL),
                  let decoded = try? JSONDecoder().decode(GnoixHostOpenRequest.self, from: data) else {
                try? fm.removeItem(at: reqURL)
                continue
            }
            if now - decoded.timestamp > 20.0 || decoded.timestamp > now + 5.0 {
                try? fm.removeItem(at: reqURL)
                continue
            }
            if let requestID, !requestID.isEmpty, decoded.requestID != requestID {
                continue
            }
            request = decoded
            matchedRequestURL = reqURL
            break
        }

        func resolveBookmark(_ bookmark: Data) -> URL? {
            var isStale = false
            guard let resolved = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) else { return nil }
            let accessed = resolved.startAccessingSecurityScopedResource()
            guard fm.fileExists(atPath: resolved.path), fm.isReadableFile(atPath: resolved.path) else {
                if accessed { resolved.stopAccessingSecurityScopedResource() }
                return nil
            }
            retainedHostOpenURLs.append(resolved)
            return resolved
        }

        func clearArtifacts() {
            if let matchedRequestURL {
                try? fm.removeItem(at: matchedRequestURL)
            }
            for (gid, container) in containers {
                try? fm.removeItem(at: container.appendingPathComponent(hostOpenRequestFileName))
                try? fm.removeItem(at: container.appendingPathComponent("GnoixShareFileBookmark.data"))
                UserDefaults(suiteName: gid)?.removeObject(forKey: "LCLaunchExtensionFileBookmark")
            }
            UserDefaults.standard.removeObject(forKey: "LCLaunchExtensionFileBookmark")
        }

        if let request {
            if let bookmarkBase64 = request.fileBookmark,
               let bookmark = Data(base64Encoded: bookmarkBase64), !bookmark.isEmpty,
               let resolved = resolveBookmark(bookmark) {
                clearArtifacts()
                return .file(resolved)
            }
            if let payload = request.payloadURL, let url = URL(string: payload) {
                if url.isFileURL {
                    if fm.fileExists(atPath: url.path), fm.isReadableFile(atPath: url.path) {
                        clearArtifacts()
                        return .file(url)
                    }
                } else if let scheme = url.scheme, !scheme.isEmpty {
                    clearArtifacts()
                    return .url(url)
                }
            }
            clearArtifacts()
            return .none
        }

        // 兜底：请求文件未写入成功时，仅接受 20 秒内的新鲜共享文件书签，避免误消费陈旧文件
        if let bookmark = pendingFileBookmarkData(maxAge: 20.0), !bookmark.isEmpty,
           let resolved = resolveBookmark(bookmark) {
            clearArtifacts()
            return .file(resolved)
        }
        return .none
    }

    /// 读取并消费分享扩展「用 Gnoix 打开」文件请求（兼容旧调用点）。
    static func consumeHostOpenFileRequest(requestID: String?) -> URL? {
        if case .file(let url) = consumeHostOpenRequest(requestID: requestID) {
            return url
        }
        return nil
    }

    /// 读取扩展写入 App Group 的文件书签并转存到宿主标准 defaults（LC 官方扩展协议）
    static func pendingFileBookmarkData(maxAge: TimeInterval? = nil) -> Data? {
        let fm = FileManager.default
        let now = Date()
        for (_, container) in accessibleGroupContainers() {
            let url = container.appendingPathComponent("GnoixShareFileBookmark.data")
            guard fm.fileExists(atPath: url.path) else { continue }
            if let maxAge {
                guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                      let mtime = attrs[.modificationDate] as? Date else { continue }
                let age = now.timeIntervalSince(mtime)
                if age > maxAge || age < -5.0 { continue }
            }
            if let data = try? Data(contentsOf: url), !data.isEmpty {
                return data
            }
        }
        if maxAge == nil {
            for gid in candidateGroupIDs() {
                if let data = UserDefaults(suiteName: gid)?.data(forKey: "LCLaunchExtensionFileBookmark"), !data.isEmpty {
                    return data
                }
            }
        }
        return nil
    }

    static func persistPendingFileBookmark() {
        guard let bookmark = pendingFileBookmarkData(), !bookmark.isEmpty else { return }
        UserDefaults.standard.set(bookmark, forKey: "LCLaunchExtensionFileBookmark")
        UserDefaults.standard.synchronize()
    }
}
