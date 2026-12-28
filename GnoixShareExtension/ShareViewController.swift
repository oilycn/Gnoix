//
//  ShareViewController.swift
//  GnoixShareExtension
//
//  对齐 LiveContainer ShareExtension 方案：
//  1. 系统分享面板内直接展示容器应用选择器（不先进入 Gnoix 宿主首页）
//  2. 通过 App Group 读取宿主同步的应用快照与图标（兼容宿主 Documents bookmark 直读兜底）
//  3. 选中应用后写入短时效启动请求，并用 LC ShareExtensionLauncher 同款 LSApplicationWorkspace
//     payloadURL 通道唤起宿主；宿主 main.m 冷启动直接切入目标客态，热启动 / 客态运行中走
//     livecontainer-launch 官方路由直启或转发分享 URL
//

import UIKit
import SwiftUI
import Combine
import UniformTypeIdentifiers

// MARK: - Shared Models

private struct ShareAppItem: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let folderName: String
    let bundleId: String
    let dataUUID: String
    let iconFileName: String?
    let urlSchemes: [String]?
}

private struct ShareSnapshot: Codable {
    let version: Int
    let updatedAt: Date
    let apps: [ShareAppItem]
}

private struct ShareLaunchRequest: Codable {
    let folderName: String
    let dataUUID: String
    let openURL: String?
    let fileBookmark: String?
    let requestID: String
    let timestamp: Double
}

private struct ShareHostOpenRequest: Codable {
    let fileBookmark: String?
    let payloadURL: String?
    let fileName: String?
    let requestID: String
    let timestamp: Double
}

private enum LoadedPayloadKind {
    case none
    case url(String)
    case file(URL)
}

private enum ShareBridgeConstants {
    static let snapshotFileName = "GnoixShareApps.json"
    static let iconsDirectoryName = "GnoixShareIcons"
    static let requestFileName = "GnoixLaunchRequest.json"
    static let hostOpenRequestFileName = "GnoixHostOpenRequest.json"
    static let docsBookmarkFileName = "GnoixShareDocsBookmark.data"
    static let bookmarkDefaultsKey = "GnoixShareDocsBookmark"
    static let fallbackGroupIDs = [
        "group.cn.oily.gnoix.lcdata",
        "group.cn.oily.gnoix",
        "group.cn.oily.Gnoix",
        "group.com.kdt.livecontainer.shared"
    ]
}

// MARK: - Host Launcher (port of LCShareExtensionLauncher)

private enum GnoixShareHostLauncher {
    private static var payloadKey: String = {
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "FBSOpenApplicationOptionKeyPayloadURL") {
            let ptr = sym.assumingMemoryBound(to: NSString.self)
            return ptr.pointee as String
        }
        return "__PayloadURL"
    }()

    static func openHost(_ url: URL, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = openOnWorkspace(url)
            DispatchQueue.main.async {
                completion(ok)
            }
        }
    }

    private static func hostBundleIdentifier() -> String? {
        guard let extID = Bundle.main.bundleIdentifier, !extID.isEmpty else { return nil }
        let parts = extID.split(separator: ".").map(String.init)
        guard parts.count >= 2 else { return extID }
        return parts.dropLast().joined(separator: ".")
    }

    private static func openOnWorkspace(_ url: URL) -> Bool {
        guard let hostID = hostBundleIdentifier(),
              let workspaceCls = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
              let workspace = workspaceCls.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject else {
            return false
        }

        // 与官方 LCShareExtensionLauncher 保持一致：等待 SpringBoard 真正接受打开请求后再结束扩展。
        // 首次冷启动 Gnoix 可能超过 2.5 秒，过早超时并走被系统拦截的 openURL 兜底会导致“第一次选择没反应”。
        let openWithConfigSel = NSSelectorFromString("openApplicationWithBundleIdentifier:usingConfiguration:completionHandler:")
        if let configCls = NSClassFromString("_LSOpenConfiguration") as? NSObject.Type,
           workspace.responds(to: openWithConfigSel) {
            let config = configCls.init()
            config.setValue([payloadKey: url as NSURL], forKey: "frontBoardOptions")

            let sema = DispatchSemaphore(value: 0)
            var succeeded = false
            typealias OpenIMP = @convention(c) (AnyObject, Selector, NSString, AnyObject, @escaping @convention(block) (ObjCBool, NSError?) -> Void) -> Void
            if let method = class_getInstanceMethod(type(of: workspace), openWithConfigSel) {
                let imp = unsafeBitCast(method_getImplementation(method), to: OpenIMP.self)
                imp(workspace, openWithConfigSel, hostID as NSString, config) { ok, _ in
                    succeeded = ok.boolValue
                    sema.signal()
                }
                _ = sema.wait(timeout: .distantFuture)
            }
            if succeeded {
                return true
            }
        }

        // 兜底：LSApplicationWorkspace openURL:
        let openURLSel = NSSelectorFromString("openURL:")
        if workspace.responds(to: openURLSel) {
            _ = workspace.perform(openURLSel, with: url as NSURL)
            usleep(150_000)
            return true
        }
        return false
    }
}

// MARK: - ViewModel

@MainActor
private final class ShareExtensionViewModel: ObservableObject {
    @Published var apps: [ShareAppItem] = []
    @Published var recommendedApps: [ShareAppItem] = []
    @Published var icons: [String: UIImage] = [:]
    @Published var payloadURLString: String?
    @Published var sharedPreviewText: String?
    @Published var payloadIsFile = false
    @Published var payloadIsIPA = false
    @Published var isLoadingApps = true
    @Published var isLaunching = false
    @Published var errorMessage: String?
    @Published var diagnosticText: String = ""

    /// 根据当前分享内容动态生成「用 Gnoix 打开」的图标与副标题（入口常驻显示）
    var hostOpenIconName: String {
        if payloadIsFile {
            let ext = URL(fileURLWithPath: sharedPreviewText ?? "").pathExtension.lowercased()
            switch ext {
            case "ipa": return "arrow.down.app.fill"
            case "gnoixplugin": return "puzzlepiece.extension.fill"
            case "gnoixvpnext": return "network.badge.shield.half.filled"
            case "dylib", "deb": return "wrench.and.screwdriver.fill"
            case "mobiledevicepairing", "plist": return "link.circle.fill"
            case "p12", "pfx", "mobileprovision": return "checkmark.seal.fill"
            default: return "doc.badge.arrow.up.fill"
            }
        }
        return "arrow.up.forward.app.fill"
    }

    var hostOpenSubtitle: String {
        if payloadIsFile {
            let fileName = sharedPreviewText ?? "文件"
            let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
            switch ext {
            case "ipa": return "选择沙盒容器或签名至主屏幕安装此 IPA"
            case "gnoixplugin": return "导入并安装此 Gnoix 宿主插件"
            case "gnoixvpnext": return "导入并内嵌此 VPN 扩展组件"
            case "dylib", "deb": return "导入到 Gnoix 公共沙盒插件库"
            case "mobiledevicepairing", "plist": return "导入设备配对文件"
            case "p12", "pfx", "mobileprovision": return "导入签名证书或描述文件"
            default: return "在 Gnoix 中打开或导入「\(fileName)」"
            }
        }
        if let url = payloadURLString, !url.isEmpty {
            return "在 Gnoix 中打开此链接"
        }
        return "打开 Gnoix 主程序"
    }

    weak var extensionContext: NSExtensionContext?
    private var groupContainers: [URL] = []
    private var iconDirectories: [URL] = []
    private var editableContainers: [URL] = []
    private var retainedBookmarkURL: URL?
    private var didLoadPayload = false
    private var remoteRecommendedBundleIDs: [String] = []
    private var payloadFileBookmarkData: Data?
    private var stagedInboxDirectoryURL: URL?
    private var groupEntries: [(gid: String, url: URL)] = []

    init() {
        loadSharedApps()
    }

    func bindContext(_ context: NSExtensionContext?) {
        if let context { extensionContext = context }
    }

    func loadPayloadIfNeeded(from context: NSExtensionContext?) {
        bindContext(context)
        guard let activeContext = extensionContext, !didLoadPayload else { return }
        didLoadPayload = true
        Task { [weak self] in
            guard let self else { return }
            let extracted = await self.extractSharedPayload(from: activeContext)
            switch extracted.kind {
            case .file(let fileURL):
                let originalName = fileURL.lastPathComponent
                // 对齐官方 LC：优先保存原始分享文件的 security-scoped bookmark，
                // 后台拷贝大文件至 App Group 暂存目录，避免阻塞分享面板主线程。
                let originalBookmark = Self.makeBookmarkData(for: fileURL)
                let inboxURL = self.stagingInboxURL()
                let groupPaths = self.groupContainers.map { $0.standardizedFileURL.path }
                let (stagedURL, createdDir) = await Task.detached(priority: .userInitiated) {
                    Self.stageFileCopyOffMain(from: fileURL, inbox: inboxURL, groupPaths: groupPaths)
                }.value
                if let createdDir {
                    self.stagedInboxDirectoryURL = createdDir
                }
                let stagedBookmark = Self.makeBookmarkData(for: stagedURL)
                let bookmark = originalBookmark ?? stagedBookmark
                self.payloadFileBookmarkData = bookmark
                self.payloadIsFile = true
                let isIPA = stagedURL.pathExtension.lowercased() == "ipa" || originalName.lowercased().hasSuffix(".ipa")
                self.payloadIsIPA = isIPA
                self.payloadURLString = stagedURL.absoluteString
                self.sharedPreviewText = originalName
            case .url(let urlString):
                self.payloadFileBookmarkData = nil
                self.payloadIsFile = false
                self.payloadIsIPA = false
                self.payloadURLString = urlString
                self.sharedPreviewText = urlString
            case .none:
                self.payloadFileBookmarkData = nil
                self.payloadIsFile = false
                self.payloadIsIPA = false
                self.payloadURLString = nil
                self.sharedPreviewText = nil
            }
            self.refreshRecommendations()
            if let urlString = self.payloadURLString, !self.payloadIsFile, let url = URL(string: urlString) {
                self.refreshRemoteRecommendation(for: url)
            }
        }
    }

    /// 将共享文件复制到 App Group Inbox（后台线程执行，避免大 IPA 阻塞分享面板 UI）
    nonisolated private static func stageFileCopyOffMain(from source: URL, inbox: URL?, groupPaths: [String]) -> (url: URL, createdDirectory: URL?) {
        guard let inbox else { return (source, nil) }
        let sourceStd = source.standardizedFileURL.path
        if groupPaths.contains(where: { sourceStd.hasPrefix($0) }) {
            return (source, nil)
        }
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        let safeName = source.lastPathComponent.isEmpty ? "shared-file" : source.lastPathComponent
        let folder = inbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let dest = folder.appendingPathComponent(safeName)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: source, to: dest)
            return (dest, folder)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return (source, nil)
        }
    }

    private static func makeBookmarkData(for url: URL) -> Data? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try? url.bookmarkData(
            options: URL.BookmarkCreationOptions(rawValue: 1 << 11),
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    private func persistFileBookmarkForBridge() {
        guard let bookmark = payloadFileBookmarkData else { return }
        for pair in groupEntries {
            let url = pair.url.appendingPathComponent("GnoixShareFileBookmark.data")
            try? bookmark.write(to: url, options: [.atomic])
            UserDefaults(suiteName: pair.gid)?.set(bookmark, forKey: "LCLaunchExtensionFileBookmark")
        }
        // 对齐 LC：即使首次启动宿主尚未创建快照/目录，也尽量写入候选 App Group 的 UserDefaults
        for gid in Self.candidateGroupIDs() {
            UserDefaults(suiteName: gid)?.set(bookmark, forKey: "LCLaunchExtensionFileBookmark")
        }
    }

    private func clearPendingFileBookmarkForBridge() {
        let fm = FileManager.default
        if let dir = stagedInboxDirectoryURL {
            try? fm.removeItem(at: dir)
            stagedInboxDirectoryURL = nil
        }
        for pair in groupEntries {
            try? fm.removeItem(at: pair.url.appendingPathComponent("GnoixShareFileBookmark.data"))
            try? fm.removeItem(at: pair.url.appendingPathComponent(ShareBridgeConstants.hostOpenRequestFileName))
            UserDefaults(suiteName: pair.gid)?.removeObject(forKey: "LCLaunchExtensionFileBookmark")
        }
        for gid in Self.candidateGroupIDs() {
            UserDefaults(suiteName: gid)?.removeObject(forKey: "LCLaunchExtensionFileBookmark")
        }
    }

    // MARK: App Group / Bookmark

    private static func profileAppGroups(bundleURL: URL) -> [String] {
        let candidates = [
            bundleURL.appendingPathComponent("embedded.mobileprovision"),
            bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("embedded.mobileprovision"),
            bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("embedded.mobileprovision")
        ]
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let start = data.range(of: Data("<?xml".utf8)),
                  let end = data.range(of: Data("</plist>".utf8), options: .backwards, in: start.lowerBound..<data.count) else {
                continue
            }
            let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
            if let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
               let entitlements = plist["Entitlements"] as? [String: Any],
               let groups = entitlements["com.apple.security.application-groups"] as? [String],
               !groups.isEmpty {
                return groups
            }
        }
        return []
    }

    private static func candidateGroupIDs() -> [String] {
        var ids: [String] = []
        func append(_ id: String) {
            guard !id.isEmpty, !ids.contains(id) else { return }
            ids.append(id)
        }
        profileAppGroups(bundleURL: Bundle.main.bundleURL).forEach(append)
        let extID = Bundle.main.bundleIdentifier ?? ""
        let parts = extID.split(separator: ".").map(String.init)
        if parts.count >= 2 {
            let hostID = parts.dropLast().joined(separator: ".")
            append("group.\(hostID)")
            let hostParts = hostID.split(separator: ".").map(String.init)
            if hostParts.count >= 2 {
                let last = hostParts.last ?? ""
                let base = hostParts.dropLast().joined(separator: ".")
                append("group.\(base)")
                if last.count == 10 {
                    append("group.\(base).\(last.lowercased())")
                }
            }
        }
        ShareBridgeConstants.fallbackGroupIDs.forEach(append)
        return ids
    }

    private func discoverContainers() -> [(gid: String, url: URL)] {
        var seen = Set<String>()
        var result: [(String, URL)] = []
        for gid in Self.candidateGroupIDs() {
            guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: gid) else { continue }
            let path = url.standardizedFileURL.path
            if seen.insert(path).inserted {
                result.append((gid, url))
            }
        }
        return result
    }

    func reportOwnContainerStorageAsync() {
        let groupURL = discoverContainers().first?.url
        guard let groupURL else { return }
        DispatchQueue.global(qos: .background).async {
            let fm = FileManager.default
            let homeURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey]
            func dirBytes(_ dir: URL) -> Int64 {
                guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: keys, options: []) else { return 0 }
                var total: Int64 = 0
                var seen = Set<String>()
                for case let fileURL as URL in enumerator {
                    autoreleasepool {
                        guard let vals = try? fileURL.resourceValues(forKeys: Set(keys)),
                              vals.isSymbolicLink != true,
                              vals.isRegularFile == true else { return }
                        var st = stat()
                        guard lstat(fileURL.path, &st) == 0 else { return }
                        let key = "\(st.st_dev):\(st.st_ino)"
                        guard seen.insert(key).inserted else { return }
                        if let alloc = vals.totalFileAllocatedSize {
                            total += Int64(alloc)
                        } else if st.st_blocks > 0 {
                            total += Int64(st.st_blocks) * 512
                        } else {
                            total += Int64(vals.fileSize ?? 0)
                        }
                    }
                }
                return total
            }
            let totalBytes = dirBytes(homeURL)
            let cacheBytes = dirBytes(homeURL.appendingPathComponent("Library/Caches", isDirectory: true))
                + dirBytes(fm.temporaryDirectory)
            let payload: [String: Any] = [
                "id": "share",
                "name": "Gnoix 分享扩展",
                "bytes": totalBytes,
                "cacheBytes": cacheBytes,
                "updatedAt": Int64(Date().timeIntervalSince1970)
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }
            let reportDir = groupURL.appendingPathComponent(".gnoix_ext_storage", isDirectory: true)
            try? fm.createDirectory(at: reportDir, withIntermediateDirectories: true)
            try? data.write(to: reportDir.appendingPathComponent("share.json"), options: [.atomic])
        }
    }

    private func loadSharedApps() {
        let fm = FileManager.default
        let pairs = discoverContainers()
        groupEntries = pairs
        let containers = pairs.map(\.url)
        groupContainers = containers
        editableContainers = containers
        var snapshot: ShareSnapshot?
        var snapshotContainer: URL?
        var iconDirs: [URL] = []

        for container in containers {
            let iconDir = container.appendingPathComponent(ShareBridgeConstants.iconsDirectoryName, isDirectory: true)
            if fm.fileExists(atPath: iconDir.path) { iconDirs.append(iconDir) }
            guard snapshot == nil else { continue }
            let url = container.appendingPathComponent(ShareBridgeConstants.snapshotFileName)
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode(ShareSnapshot.self, from: data) {
                snapshot = decoded
                snapshotContainer = container
            }
        }

        var apps = snapshot?.apps ?? []
        iconDirectories = iconDirs
        if let snapshotContainer, !iconDirs.contains(snapshotContainer.appendingPathComponent(ShareBridgeConstants.iconsDirectoryName, isDirectory: true)) {
            let iconDir = snapshotContainer.appendingPathComponent(ShareBridgeConstants.iconsDirectoryName, isDirectory: true)
            if fm.fileExists(atPath: iconDir.path) { iconDirectories.insert(iconDir, at: 0) }
        }

        // 兜底：按 LC 方式读取宿主写入的 Documents 安全作用域书签，直接扫描 Applications
        if apps.isEmpty {
            if let bookmarkURL = resolveDocumentsBookmark(containers: containers) {
                retainedBookmarkURL = bookmarkURL
                apps = scanAppsFromDocuments(bookmarkURL)
            }
        }

        self.apps = apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        loadIcons(for: self.apps)
        refreshRecommendations()
        isLoadingApps = false
        let hasBookmark = retainedBookmarkURL != nil
        diagnosticText = "容器数 \(containers.count)，快照应用 \(snapshot?.apps.count ?? 0)，书签 \(hasBookmark ? "可用" : "无")"
    }

    private func resolveDocumentsBookmark(containers: [URL]) -> URL? {
        let fm = FileManager.default
        var bookmarkData: Data?
        for container in containers {
            let url = container.appendingPathComponent(ShareBridgeConstants.docsBookmarkFileName)
            if let data = try? Data(contentsOf: url), !data.isEmpty {
                bookmarkData = data
                break
            }
        }
        if bookmarkData == nil {
            for gid in Self.candidateGroupIDs() {
                if let data = UserDefaults(suiteName: gid)?.data(forKey: ShareBridgeConstants.bookmarkDefaultsKey), !data.isEmpty {
                    bookmarkData = data
                    break
                }
            }
        }
        guard let bookmarkData else { return nil }
        do {
            var isStale = false
            let url = try URL(resolvingBookmarkData: bookmarkData, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale)
            _ = url.startAccessingSecurityScopedResource()
            return url
        } catch {
            return nil
        }
    }

    private func scanAppsFromDocuments(_ docsURL: URL) -> [ShareAppItem] {
        let fm = FileManager.default
        let appsDir = docsURL.appendingPathComponent("Applications", isDirectory: true)
        guard let dirs = try? fm.contentsOfDirectory(at: appsDir, includingPropertiesForKeys: nil) else { return [] }
        var result: [ShareAppItem] = []
        for appURL in dirs where appURL.pathExtension.lowercased() == "app" {
            guard let info = NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist")) as? [String: Any] else { continue }
            let appInfo = (NSDictionary(contentsOf: appURL.appendingPathComponent("LCAppInfo.plist")) as? [String: Any]) ?? [:]
            let folderName = appURL.lastPathComponent
            let name = (info["CFBundleDisplayName"] as? String)
                ?? (info["CFBundleName"] as? String)
                ?? (info["CFBundleExecutable"] as? String)
                ?? folderName
            let bundleId = (appInfo["LCOrignalBundleIdentifier"] as? String)
                ?? (info["CFBundleIdentifier"] as? String)
                ?? "unknown"
            let dataUUID = (appInfo["LCDataUUID"] as? String) ?? ""
            guard !dataUUID.isEmpty else { continue }
            let schemes = ((info["CFBundleURLTypes"] as? [[String: Any]]) ?? [])
                .flatMap { ($0["CFBundleURLSchemes"] as? [String]) ?? [] }
            var iconFileName: String? = nil
            for cand in ["LCAppIconLight.png", "LCAppIconDark.png", "AppIcon60x60@3x.png"] {
                if fm.fileExists(atPath: appURL.appendingPathComponent(cand).path) {
                    iconFileName = cand
                    break
                }
            }
            result.append(ShareAppItem(id: "fallback|\(folderName)", name: name, folderName: folderName, bundleId: bundleId, dataUUID: dataUUID, iconFileName: iconFileName, urlSchemes: schemes))
        }
        return result
    }

    private func loadIcons(for apps: [ShareAppItem]) {
        let fm = FileManager.default
        var loaded: [String: UIImage] = [:]
        for app in apps {
            guard let fileName = app.iconFileName else { continue }
            // snapshot 图标写入 App Group
            for dir in iconDirectories {
                let path = dir.appendingPathComponent(fileName).path
                if let data = fm.contents(atPath: path), let img = UIImage(data: data) {
                    loaded[app.id] = img
                    break
                }
            }
            // 书签直接读取应用目录内 LC 图标
            if loaded[app.id] == nil, let docsURL = retainedBookmarkURL {
                let appPath = docsURL.appendingPathComponent("Applications").appendingPathComponent(app.folderName).appendingPathComponent(fileName)
                if let data = fm.contents(atPath: appPath.path), let img = UIImage(data: data) {
                    loaded[app.id] = img
                }
            }
        }
        icons = loaded
    }

    // MARK: Payload

    private func extractSharedPayload(from context: NSExtensionContext?) async -> (kind: LoadedPayloadKind, preview: String?) {
        guard let items = context?.inputItems as? [NSExtensionItem] else { return (.none, nil) }
        let providers = items.flatMap { $0.attachments ?? [] }

        // 1. 优先 URL / file URL attachment（Files、Safari、Telegram、微信文件等）
        for provider in providers {
            var types = provider.registeredTypeIdentifiers.filter { type in
                if type == "public.file-url" { return true }
                if let ut = UTType(type) { return ut.conforms(to: .url) || ut.conforms(to: .fileURL) }
                return false
            }
            if types.isEmpty && provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                types = [UTType.url.identifier]
            }
            for type in types where provider.hasItemConformingToTypeIdentifier(type) {
                if let item = try? await provider.loadItem(forTypeIdentifier: type),
                   let parsed = Self.parseURLItem(item) {
                    return parsed
                }
            }
        }

        // 2. 纯文本 attachment / Safari 网页文本（提取其中链接）
        for provider in providers {
            var textTypes = provider.registeredTypeIdentifiers.filter { type in
                guard let ut = UTType(type) else { return false }
                return ut.conforms(to: .plainText) || ut.conforms(to: .text)
            }
            if textTypes.isEmpty && provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                textTypes = [UTType.plainText.identifier]
            }
            for type in textTypes where provider.hasItemConformingToTypeIdentifier(type) {
                if let item = try? await provider.loadItem(forTypeIdentifier: type) {
                    let text: String?
                    if let str = item as? String {
                        text = str
                    } else if let data = item as? Data {
                        text = String(data: data, encoding: .utf8)
                    } else if let attr = item as? NSAttributedString {
                        text = attr.string
                    } else {
                        text = nil
                    }
                    if let text, let url = Self.extractFirstURL(from: text) {
                        return (.url(url), url)
                    }
                }
            }
        }
        for item in items {
            if let attr = item.attributedContentText?.string, let url = Self.extractFirstURL(from: attr) {
                return (.url(url), url)
            }
        }

        // 3. 其它文件类型（部分分享来源只提供 data / 自定义 UTI）：复制到 App Group 临时 Inbox 后作为文件转发
        for provider in providers {
            let types = provider.registeredTypeIdentifiers.filter { type in
                if type == "public.file-url" || type == "public.url" { return false }
                guard let ut = UTType(type) else { return false }
                if ut.conforms(to: .plainText) || ut.conforms(to: .text) || ut.conforms(to: .url) { return false }
                return true
            }
            for type in types where provider.hasItemConformingToTypeIdentifier(type) {
                if let staged = await Self.stageFileRepresentation(from: provider, typeIdentifier: type, inbox: stagingInboxURL()) {
                    return (.file(staged), staged.lastPathComponent)
                }
                if let item = try? await provider.loadItem(forTypeIdentifier: type) {
                    if let data = item as? Data,
                       data.count <= 15 * 1024 * 1024,
                       let staged = Self.stageData(data, suggestedName: provider.suggestedName, typeIdentifier: type, inbox: stagingInboxURL()) {
                        return (.file(staged), staged.lastPathComponent)
                    }
                    if let url = item as? URL {
                        if url.isFileURL { return (.file(url), url.lastPathComponent) }
                        if let normalized = Self.normalizeURLString(url.absoluteString) { return (.url(normalized), normalized) }
                    }
                    if let str = item as? String, let normalized = Self.normalizeURLString(str) {
                        return (.url(normalized), normalized)
                    }
                }
            }
        }
        return (.none, nil)
    }

    private static func parseURLItem(_ item: NSSecureCoding?) -> (kind: LoadedPayloadKind, preview: String?)? {
        if let url = item as? URL {
            if url.isFileURL {
                return (.file(url), url.lastPathComponent)
            }
            return (.url(url.absoluteString), url.absoluteString)
        }
        if let str = item as? String {
            if let url = URL(string: str), url.isFileURL {
                return (.file(url), url.lastPathComponent)
            }
            if let normalized = normalizeURLString(str) {
                return (.url(normalized), normalized)
            }
        }
        if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
            if let url = URL(string: str), url.isFileURL {
                return (.file(url), url.lastPathComponent)
            }
            if let normalized = normalizeURLString(str) {
                return (.url(normalized), normalized)
            }
        }
        return nil
    }

    private func stagingInboxURL() -> URL? {
        guard let base = groupContainers.first else { return nil }
        let inbox = base.appendingPathComponent("GnoixShareInbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        return inbox
    }

    private static func stageFileRepresentation(from provider: NSItemProvider, typeIdentifier: String, inbox: URL?) async -> URL? {
        guard let inbox else { return nil }
        return await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let originalName = url.lastPathComponent
                let safeName = originalName.isEmpty ? "shared-file" : originalName
                let dest = inbox.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(safeName)")
                do {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.copyItem(at: url, to: dest)
                    continuation.resume(returning: dest)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func stageData(_ data: Data, suggestedName: String?, typeIdentifier: String, inbox: URL?) -> URL? {
        guard let inbox else { return nil }
        let baseName = (suggestedName?.isEmpty == false) ? suggestedName! : "\(typeIdentifier.replacingOccurrences(of: ".", with: "_"))-shared"
        let dest = inbox.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(baseName)")
        do {
            try data.write(to: dest, options: [.atomic])
            return dest
        } catch {
            return nil
        }
    }

    private static func normalizeURLString(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), let scheme = url.scheme, !scheme.isEmpty, trimmed.contains("://") {
            return trimmed
        }
        return extractFirstURL(from: trimmed)
    }

    private static func extractFirstURL(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = URL(string: trimmed), let scheme = direct.scheme, !scheme.isEmpty, trimmed.contains("://") {
            return trimmed
        }
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = detector.firstMatch(in: trimmed, options: [], range: range), let url = match.url {
                return url.absoluteString
            }
        }
        return nil
    }

    // MARK: Recommendations

    private func refreshRecommendations() {
        var result: [ShareAppItem] = []
        for app in apps {
            let bundle = app.bundleId.lowercased()
            if remoteRecommendedBundleIDs.contains(where: { $0.lowercased() == bundle }) {
                result.append(app)
            }
        }
        if let urlString = payloadURLString, let url = URL(string: urlString) {
            if let scheme = url.scheme?.lowercased(), scheme != "http", scheme != "https" {
                if let match = apps.first(where: { ($0.urlSchemes ?? []).contains(where: { $0.lowercased() == scheme }) }) {
                    if !result.contains(where: { $0.id == match.id }) { result.insert(match, at: 0) }
                }
            } else if let host = url.host?.lowercased() {
                let hints: [(domains: [String], keywords: [String], schemes: [String])] = [
                    (["work.weixin.qq.com", "wework"], ["企业微信", "wecom"], ["wxwork"]),
                    (["weixin.qq.com", "mp.weixin.qq.com"], ["微信", "wechat"], ["weixin", "wechat"]),
                    (["bilibili.com", "b23.tv"], ["哔哩", "bili"], ["bilibili"]),
                    (["xiaohongshu.com", "xhslink.com"], ["小红书", "red"], ["xhsdiscover"]),
                    (["douyin.com", "iesdouyin.com"], ["抖音", "douyin"], ["snssdk1128", "aweme"]),
                    (["t.me", "telegram.me", "telegram.org"], ["telegram", "tg"], ["tg", "telegram"]),
                    (["x.com", "twitter.com"], ["twitter"], ["twitter"]),
                    (["youtube.com", "youtu.be"], ["youtube", "tube"], ["youtube"]),
                    (["zhihu.com"], ["知乎", "zhihu"], ["zhihu"]),
                    (["weibo.com", "weibo.cn"], ["微博", "weibo"], ["sinaweibo"]),
                    (["taobao.com", "tmall.com", "tb.cn"], ["淘宝", "天猫"], ["taobao", "tbopen"]),
                    (["jd.com", "3.cn"], ["京东"], ["openapp.jdmobile"])
                ]
                for hint in hints where hint.domains.contains(where: { host == $0 || host.hasSuffix(".\($0)") || host.contains($0) }) {
                    if let schemeMatch = hint.schemes.compactMap({ s in apps.first(where: { ($0.urlSchemes ?? []).contains(where: { $0.lowercased() == s }) }) }).first {
                        if !result.contains(where: { $0.id == schemeMatch.id }) { result.insert(schemeMatch, at: 0) }
                    } else if let nameMatch = apps.first(where: { app in
                        let hay = "\(app.name) \(app.bundleId)".lowercased()
                        return hint.keywords.contains(where: { hay.contains($0) })
                    }) {
                        if !result.contains(where: { $0.id == nameMatch.id }) { result.insert(nameMatch, at: 0) }
                    }
                    break
                }
            }
        }
        recommendedApps = result
    }

    private func refreshRemoteRecommendation(for url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https", let host = url.host?.lowercased(), !host.isEmpty else { return }
        Task { [weak self] in
            let bundleIDs = await Self.fetchAssociatedBundleIDs(host: host)
            guard !bundleIDs.isEmpty else { return }
            await MainActor.run {
                guard let self else { return }
                self.remoteRecommendedBundleIDs = bundleIDs
                self.refreshRecommendations()
            }
        }
    }

    private static func fetchAssociatedBundleIDs(host: String) async -> [String] {
        var hosts = [host]
        if host.hasPrefix("www.") { hosts.append(String(host.dropFirst(4))) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 4
        let session = URLSession(configuration: config)
        for candidate in hosts {
            let urls = [
                URL(string: "https://\(candidate)/.well-known/apple-app-site-association"),
                URL(string: "https://\(candidate)/apple-app-site-association")
            ].compactMap { $0 }
            for url in urls {
                if let (data, _) = try? await session.data(from: url),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let applinks = json["applinks"] as? [String: Any],
                   let details = applinks["details"] as? [[String: Any]] {
                    var ids: [String] = []
                    for detail in details {
                        if let appID = detail["appID"] as? String, let id = appID.split(separator: ".").dropFirst().joined(separator: ".") as String? {
                            ids.append(id)
                        }
                        if let appIDs = detail["appIDs"] as? [String] {
                            for appID in appIDs {
                                if let id = appID.split(separator: ".").dropFirst().joined(separator: ".") as String? {
                                    ids.append(id)
                                }
                            }
                        }
                    }
                    if !ids.isEmpty { return ids }
                }
            }
        }
        return []
    }

    // MARK: Launch

    private func makeLaunchRequest(app: ShareAppItem) -> ShareLaunchRequest {
        let bookmarkBase64 = payloadFileBookmarkData?.base64EncodedString()
        return ShareLaunchRequest(
            folderName: app.folderName,
            dataUUID: app.dataUUID,
            openURL: normalizedOpenURLForLaunch(),
            fileBookmark: bookmarkBase64,
            requestID: UUID().uuidString,
            timestamp: Date().timeIntervalSince1970
        )
    }

    private func normalizedOpenURLForLaunch() -> String? {
        guard let payloadURLString, !payloadURLString.isEmpty else { return nil }
        return payloadURLString
    }

    private func writeLaunchRequest(_ req: ShareLaunchRequest) -> Bool {
        guard let data = try? JSONEncoder().encode(req) else { return false }
        var wrote = false
        for container in editableContainers {
            let url = container.appendingPathComponent(ShareBridgeConstants.requestFileName)
            do {
                try data.write(to: url, options: [.atomic])
                wrote = true
            } catch {}
        }
        return wrote
    }

    private func buildLiveContainerLaunchURL(app: ShareAppItem, openURL: String?) -> URL? {
        var components = URLComponents()
        components.scheme = "gnoix"
        components.host = "livecontainer-launch"
        var items = [
            URLQueryItem(name: "bundle-name", value: app.folderName),
            URLQueryItem(name: "container-folder-name", value: app.dataUUID)
        ]
        if let openURL, !openURL.isEmpty {
            items.append(URLQueryItem(name: "open-url", value: Data(openURL.utf8).base64EncodedString()))
        }
        components.queryItems = items
        return components.url
    }

    func launch(app: ShareAppItem) {
        guard !isLaunching else { return }
        guard let launchURL = buildLiveContainerLaunchURL(app: app, openURL: normalizedOpenURLForLaunch()) else {
            errorMessage = "无法生成启动链接"
            return
        }
        isLaunching = true
        persistFileBookmarkForBridge()
        let request = makeLaunchRequest(app: app)
        _ = writeLaunchRequest(request)
        let context = extensionContext
        GnoixShareHostLauncher.openHost(launchURL) { [weak self] ok in
            if !ok {
                context?.open(launchURL, completionHandler: nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (ok ? 0 : 0.35)) {
                self?.isLaunching = false
                context?.completeRequest(returningItems: nil, completionHandler: nil)
            }
        }
    }

    private func writeHostOpenRequest(_ request: ShareHostOpenRequest) -> Bool {
        guard let data = try? JSONEncoder().encode(request) else { return false }
        var wrote = false
        for container in editableContainers {
            let url = container.appendingPathComponent(ShareBridgeConstants.hostOpenRequestFileName)
            do {
                try data.write(to: url, options: [.atomic])
                wrote = true
            } catch {}
        }
        return wrote
    }

    /// 选择「用 Gnoix 打开」：把共享文件书签写入 App Group 请求文件，并打开 Gnoix 宿主走正常导入/安装流程
    func openInGnoix() {
        guard !isLaunching else { return }
        persistFileBookmarkForBridge()
        let requestID = UUID().uuidString
        let request = ShareHostOpenRequest(
            fileBookmark: payloadFileBookmarkData?.base64EncodedString(),
            payloadURL: payloadURLString,
            fileName: sharedPreviewText,
            requestID: requestID,
            timestamp: Date().timeIntervalSince1970
        )
        _ = writeHostOpenRequest(request)
        var components = URLComponents()
        components.scheme = "gnoix"
        components.host = "open-in-gnoix"
        components.queryItems = [URLQueryItem(name: "requestID", value: requestID)]
        guard let launchURL = components.url else {
            errorMessage = "无法生成打开链接"
            return
        }
        isLaunching = true
        let context = extensionContext
        GnoixShareHostLauncher.openHost(launchURL) { [weak self] ok in
            if !ok {
                context?.open(launchURL, completionHandler: nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (ok ? 0.25 : 0.35)) {
                self?.isLaunching = false
                context?.completeRequest(returningItems: nil, completionHandler: nil)
            }
        }
    }

    /// 无应用快照时的兜底：沿用旧版 open-url 路由交给宿主弹应用选择器
    func openHostFallbackPicker() {
        let context = extensionContext
        let targetURL: URL
        if let payloadURLString, let data = payloadURLString.data(using: .utf8) {
            var comps = URLComponents()
            comps.scheme = "gnoix"
            comps.host = "open-url"
            comps.queryItems = [URLQueryItem(name: "url", value: data.base64EncodedString())]
            targetURL = comps.url ?? URL(string: "gnoix://widget/open")!
        } else {
            targetURL = URL(string: "gnoix://widget/open")!
        }
        GnoixShareHostLauncher.openHost(targetURL) { [weak self] _ in
            DispatchQueue.main.async {
                self?.isLaunching = false
                context?.completeRequest(returningItems: nil, completionHandler: nil)
            }
        }
    }

    func cancel() {
        clearPendingFileBookmarkForBridge()
        extensionContext?.cancelRequest(withError: NSError(domain: "GnoixShareExtension", code: NSUserCancelledError, userInfo: [NSLocalizedDescriptionKey: "Cancelled"]))
    }
}

// MARK: - SwiftUI Views

private struct ShareExtensionRootView: View {
    @ObservedObject var viewModel: ShareExtensionViewModel
    private let columns = [GridItem(.adaptive(minimum: 58, maximum: 70), spacing: 10)]

    var body: some View {
        NavigationStack {
            ZStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        let suggestedApps = viewModel.recommendedApps
                        if !suggestedApps.isEmpty {
                            if let preview = viewModel.sharedPreviewText, !preview.isEmpty {
                                sharedURLPreview(preview)
                            }
                            // 存在 URL/域名推荐应用时，「用 Gnoix 打开」常驻在推荐区第一位
                            suggestedSection(apps: suggestedApps, showsInstallAction: true)
                        } else {
                            // 无推荐应用时始终常驻顶部「用 Gnoix 打开」入口（不再仅限 IPA）
                            gnoixOpenCard
                            if !viewModel.payloadIsFile, let preview = viewModel.sharedPreviewText, !preview.isEmpty {
                                sharedURLPreview(preview)
                            }
                        }

                        if viewModel.isLoadingApps {
                            VStack(spacing: 10) {
                                ProgressView()
                                Text("正在读取容器应用列表...")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 32)
                        } else if viewModel.apps.isEmpty {
                            Text(viewModel.payloadIsIPA
                                 ? "请先在 Gnoix 中添加容器应用；也可以点击上方「用 Gnoix 打开」直接安装 IPA。"
                                 : "暂无已同步的容器应用；可直接点击上方「用 Gnoix 打开」导入文件或打开主程序。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                            Text("诊断: \(viewModel.diagnosticText)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                        } else {
                            appSection(title: "应用", apps: viewModel.apps)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                }

                if viewModel.isLaunching {
                    Color.black.opacity(0.18).ignoresSafeArea()
                    ProgressView("正在打开...")
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .background(.regularMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { viewModel.cancel() }
                }
            }
            .navigationTitle("Gnoix")
            .navigationBarTitleDisplayMode(.inline)
            .alert("无法打开", isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } }
            )) {
                Button("好的") { viewModel.errorMessage = nil }
            } message: {
                Text(viewModel.errorMessage ?? "")
            }
        }
    }

    private var gnoixOpenCard: some View {
        Button {
            viewModel.openInGnoix()
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.30, green: 0.55, blue: 1.0),
                                    Color(red: 0.08, green: 0.37, blue: 0.87)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 44, height: 44)
                    Image(systemName: viewModel.hostOpenIconName)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("用 Gnoix 打开")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(viewModel.hostOpenSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func suggestedSection(apps: [ShareAppItem], showsInstallAction: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("推荐")
                .font(.headline)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                if showsInstallAction {
                    installGridEntry
                }
                ForEach(apps) { app in
                    appGridEntry(app)
                }
            }
        }
    }

    private var installGridEntry: some View {
        Button {
            viewModel.openInGnoix()
        } label: {
            VStack(spacing: 7) {
                Image(systemName: viewModel.hostOpenIconName)
                    .font(.system(size: 23, weight: .semibold))
                    .frame(width: 52, height: 52)
                    .foregroundStyle(.primary)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 52 * 0.2667, style: .continuous))
                Text("用 Gnoix 打开")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .foregroundStyle(.primary)
                    .frame(width: 64, height: 32, alignment: .top)
            }
            .frame(width: 64)
        }
        .buttonStyle(.plain)
    }

    private func appGridEntry(_ app: ShareAppItem) -> some View {
        Button {
            viewModel.launch(app: app)
        } label: {
            VStack(spacing: 7) {
                appIconView(app)
                    .frame(width: 52, height: 52)
                Text(app.name)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(width: 64, height: 32, alignment: .top)
            }
            .frame(width: 64)
        }
        .buttonStyle(.plain)
    }

    private func sharedURLPreview(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "link")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.and.arrow.up.on.square")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text("未读取到容器应用列表")
                .font(.headline)
            Text("请先打开一次 Gnoix 同步应用列表；也可以直接进入 Gnoix 选择应用。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                viewModel.openHostFallbackPicker()
            } label: {
                Label("打开 Gnoix 选择应用", systemImage: "arrow.up.forward.app")
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.borderedProminent)
            Text("诊断: \(viewModel.diagnosticText)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private func appSection(title: String, apps: [ShareAppItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                ForEach(apps) { app in
                    appGridEntry(app)
                }
            }
        }
    }

    @ViewBuilder
    private func appIconView(_ app: ShareAppItem) -> some View {
        if let icon = viewModel.icons[app.id] {
            Image(uiImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 52 * 0.2667, style: .continuous))
        } else {
            Image(systemName: "app")
                .font(.system(size: 26))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(.secondary)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 52 * 0.2667, style: .continuous))
        }
    }
}

// MARK: - Extension Principal View Controller

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private let viewModel = ShareExtensionViewModel()
    private var hostingController: UIHostingController<ShareExtensionRootView>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        viewModel.bindContext(extensionContext)
        viewModel.reportOwnContainerStorageAsync()
        let root = ShareExtensionRootView(viewModel: viewModel)
        let hosting = UIHostingController(rootView: root)
        hosting.view.backgroundColor = .clear
        addChild(hosting)
        view.addSubview(hosting.view)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        hosting.didMove(toParent: self)
        hostingController = hosting
        viewModel.loadPayloadIfNeeded(from: extensionContext)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        viewModel.loadPayloadIfNeeded(from: extensionContext)
    }

    override func beginRequest(with context: NSExtensionContext) {
        super.beginRequest(with: context)
        viewModel.bindContext(context)
        viewModel.loadPayloadIfNeeded(from: context)
    }
}
