//
//  GnoixDeveloperDiskImageManager.swift
//  Gnoix
//
//  宿主侧开发者磁盘镜像 (DDI) 自动下载与挂载：
//  - iOS 17.4 ~ 26.3 使用 Personalized DDI + image_mounter_mount_personalized_rsd
//  - iOS 26.4+（含 iOS 27）使用 Cryptex DDI + cryptexd_install_ddi
//  - 复用 SideRemoteInstallerService 的免 VPN 直连 / 回环 VPN RSD 隧道，无需 StikDebug / 电脑
//  - 首次挂载从 doronz88/DeveloperDiskImage 开源镜像下载约 20MB 资源并缓存到 Application Support
//

import Foundation
import Combine
import Darwin
import GnoixPluginKit

// MARK: - DDI 镜像类型

public enum GnoixDDIImageVariant: String, Equatable, Sendable {
    case personalized = "Xcode_iOS_DDI_Personalized"
    case cryptex = "Xcode_iOS_DDI_Cryptex"

    public var displayName: String {
        switch self {
        case .personalized: return "Personalized DDI"
        case .cryptex: return "Cryptex DDI"
        }
    }

    public var requiredFiles: [String] {
        switch self {
        case .personalized:
            return ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache"]
        case .cryptex:
            return [
                "BuildManifest.plist",
                "Image.dmg",
                "Image.dmg.trustcache",
                "Image.dmg.cryptex_info",
                "Image.dmg.root_hash"
            ]
        }
    }

    /// 与 StikDebug / pymobiledevice3 一致：iOS 26.4+ 使用 Cryptex DDI。
    public static func forCurrentDevice() -> GnoixDDIImageVariant {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        if version.majorVersion > 26 || (version.majorVersion == 26 && version.minorVersion >= 4) {
            return .cryptex
        }
        return .personalized
    }
}

// MARK: - 挂载状态

public enum GnoixDDIState: Equatable {
    case idle
    case checking
    case notMounted(GnoixDDIImageVariant)
    case downloading(variant: GnoixDDIImageVariant, file: String, index: Int, total: Int)
    case mounting(GnoixDDIImageVariant)
    case mounted(GnoixDDIImageVariant)
    case unsupported(String)
    case failed(String)

    public var isMounted: Bool {
        if case .mounted = self { return true }
        return false
    }

    public var isBusy: Bool {
        switch self {
        case .checking, .downloading, .mounting:
            return true
        default:
            return false
        }
    }

    public var isFailed: Bool {
        switch self {
        case .failed, .unsupported:
            return true
        default:
            return false
        }
    }
}

// MARK: - 宿主 DDI 管理器

@MainActor
public final class GnoixDeveloperDiskImageManager: ObservableObject {
    public static let shared = GnoixDeveloperDiskImageManager()

    @Published public private(set) var state: GnoixDDIState = .idle
    @Published public private(set) var progress: Double = 0

    private static let downloadSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 300
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: config)
    }()

    private static let bootMountedCacheKey = "gnoix_ddi_mounted_boot_cache_v1"

    private static func currentBootSessionID() -> String {
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        var boottime = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctl(&mib, 2, &boottime, &size, nil, 0) == 0, boottime.tv_sec > 0 else {
            return "0"
        }
        return String(boottime.tv_sec)
    }

    private var activeTask: Task<Void, Error>?
    private var mountedKey: String?

    private init() {}

    public var isMounted: Bool {
        state.isMounted
    }

    public var isBusy: Bool {
        state.isBusy
    }

    public var isFailed: Bool {
        state.isFailed
    }

    public var statusText: String {
        switch state {
        case .idle:
            return "尚未检测"
        case .checking:
            return "正在检测 DDI 状态..."
        case .notMounted(let variant):
            return "未挂载 · 需要 \(variant.displayName)"
        case .downloading(_, let file, let index, let total):
            return "下载 DDI \(index)/\(total)：\(file)"
        case .mounting(let variant):
            return "正在挂载 \(variant.displayName)..."
        case .mounted(let variant):
            return "已挂载 · \(variant.displayName)"
        case .unsupported(let message):
            return message
        case .failed(let message):
            return "挂载失败：\(message)"
        }
    }

    public var hintText: String {
        switch state {
        case .idle:
            return "多任务 / 影核真 JIT 首次运行会自动挂载；也可点此手动完成"
        case .checking:
            return "正在通过当前本机直连 / 回环 RSD 通道查询 image_mounter / cryptexd"
        case .notMounted:
            return "需要联网下载约 20MB 开发者镜像（开源镜像仓库），缓存后无需重复下载"
        case .downloading:
            return "正在从开源开发者镜像仓库下载，请保持网络畅通"
        case .mounting:
            return "正在通过 RSD 通道写入并挂载开发者镜像，请稍候"
        case .mounted:
            return "debug_proxy 已就绪，可进行多任务 / 影核真 JIT（仍需开启开发者模式）"
        case .unsupported(let message):
            return message
        case .failed:
            return "请确认已开启开发者模式、已导入 GnoixPair 配对文件，且当前网络通道可达设备"
        }
    }

    /// 仅刷新已挂载状态，不触发下载或安装。
    @discardableResult
    public func refreshStatus(pairing: PairingFile? = nil) async -> Bool {
        guard Self.supportsCurrentSystem() else {
            state = .unsupported("当前系统低于 iOS 17.4，暂不支持宿主自动挂载 DDI")
            progress = 0
            return false
        }
        guard let resolved = pairing ?? AutoSignManager.shared.pairingFile else {
            state = .failed("未导入配对文件")
            progress = 0
            return false
        }
        if activeTask != nil {
            return isMounted
        }
        let variant = GnoixDDIImageVariant.forCurrentDevice()
        let key = Self.cacheKey(for: resolved, variant: variant)
        state = .checking
        progress = 0.05
        do {
            let mounted = try await Self.runBlocking {
                try SideRemoteInstallerService.shared.isDeveloperDiskImageMounted(pairing: resolved, variant: variant)
            }
            if mounted {
                mountedKey = key
                state = .mounted(variant)
                progress = 1
                return true
            } else {
                mountedKey = nil
                state = .notMounted(variant)
                progress = 0
                return false
            }
        } catch {
            mountedKey = nil
            let msg = Self.readableError(error)
            state = .failed(msg)
            progress = 0
            return false
        }
    }

    /// 确保当前设备的 DDI 已挂载；已挂载时快速返回，否则自动下载并挂载（含合并并发调用）。
    public func ensureMounted(pairing: PairingFile? = nil, force: Bool = false) async throws {
        guard Self.supportsCurrentSystem() else {
            let msg = "当前系统低于 iOS 17.4，暂不支持宿主自动挂载 DDI"
            state = .unsupported(msg)
            progress = 0
            throw Self.makeError(msg)
        }
        guard let resolved = pairing ?? AutoSignManager.shared.pairingFile else {
            let msg = "未导入配对文件，无法挂载开发者镜像 (DDI)"
            state = .failed(msg)
            progress = 0
            throw Self.makeError(msg)
        }

        let variant = GnoixDDIImageVariant.forCurrentDevice()
        let key = Self.cacheKey(for: resolved, variant: variant)
        let bootToken = "\(key)|\(Self.currentBootSessionID())"
        if !force, (mountedKey == key || UserDefaults.standard.string(forKey: Self.bootMountedCacheKey) == bootToken) {
            mountedKey = key
            state = .mounted(variant)
            progress = 1
            return
        }

        if let existing = activeTask {
            try await existing.value
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            try await self.performEnsureMounted(pairing: resolved, variant: variant, key: key, force: force)
        }
        activeTask = task
        do {
            try await task.value
            activeTask = nil
        } catch {
            activeTask = nil
            throw error
        }
    }

    // MARK: - 核心流程

    private func performEnsureMounted(
        pairing: PairingFile,
        variant: GnoixDDIImageVariant,
        key: String,
        force: Bool = false
    ) async throws {
        let bootToken = "\(key)|\(Self.currentBootSessionID())"
        state = .checking
        progress = 0.02
        SystemLogManager.shared.log("[DDI] 开始检查开发者磁盘镜像 (\(variant.displayName))", level: .info, tag: "DDI")

        let mounted: Bool
        do {
            mounted = try await Self.runBlocking {
                try SideRemoteInstallerService.shared.isDeveloperDiskImageMounted(pairing: pairing, variant: variant)
            }
        } catch {
            let msg = Self.readableError(error)
            mountedKey = nil
            if force {
                UserDefaults.standard.removeObject(forKey: Self.bootMountedCacheKey)
            }
            state = .failed(msg)
            progress = 0
            SystemLogManager.shared.log("[DDI] 查询挂载状态失败：\(msg)", level: .warn, tag: "DDI")
            throw Self.makeError(msg)
        }

        if mounted {
            mountedKey = key
            UserDefaults.standard.set(bootToken, forKey: Self.bootMountedCacheKey)
            state = .mounted(variant)
            progress = 1
            SystemLogManager.shared.log("[DDI] ✅ 开发者磁盘镜像已挂载 (\(variant.displayName))", level: .info, tag: "DDI")
            return
        }

        mountedKey = nil
        UserDefaults.standard.removeObject(forKey: Self.bootMountedCacheKey)
        state = .notMounted(variant)
        progress = 0.05

        let assetsDirectory: URL
        do {
            assetsDirectory = try await prepareAssets(variant: variant)
        } catch {
            let msg = Self.readableError(error)
            state = .failed(msg)
            progress = 0
            SystemLogManager.shared.log("[DDI] 下载/准备资源失败：\(msg)", level: .error, tag: "DDI")
            throw Self.makeError(msg)
        }

        state = .mounting(variant)
        progress = 0.9
        do {
            try await Self.runBlocking {
                try SideRemoteInstallerService.shared.mountDeveloperDiskImage(
                    pairing: pairing,
                    variant: variant,
                    assetDirectory: assetsDirectory.path
                )
            }
        } catch {
            // 与 StikDebug 一致：挂载调用报错但设备实际已挂载时视为成功
            let actuallyMounted = (try? await Self.runBlocking {
                try SideRemoteInstallerService.shared.isDeveloperDiskImageMounted(pairing: pairing, variant: variant)
            }) ?? false
            if !actuallyMounted {
                let msg = Self.readableError(error)
                state = .failed(msg)
                progress = 0
                SystemLogManager.shared.log("[DDI] ❌ 挂载失败：\(msg)", level: .error, tag: "DDI")
                throw Self.makeError(msg)
            }
        }

        mountedKey = key
        UserDefaults.standard.set(bootToken, forKey: Self.bootMountedCacheKey)
        state = .mounted(variant)
        progress = 1
        SystemLogManager.shared.log("[DDI] ✅ 开发者磁盘镜像挂载成功 (\(variant.displayName))", level: .info, tag: "DDI")
    }

    // MARK: - 资源下载与缓存

    private func prepareAssets(variant: GnoixDDIImageVariant) async throws -> URL {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw Self.makeError("无法定位 Application Support 目录")
        }
        let dir = appSupport
            .appendingPathComponent("Gnoix", isDirectory: true)
            .appendingPathComponent("DDI", isDirectory: true)
            .appendingPathComponent(variant.rawValue, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let files = variant.requiredFiles
        for (index, filename) in files.enumerated() {
            let destination = dir.appendingPathComponent(filename)
            if Self.isValidAsset(at: destination, filename: filename) {
                continue
            }
            try? fm.removeItem(at: destination)
            state = .downloading(variant: variant, file: filename, index: index + 1, total: files.count)
            progress = 0.05 + 0.8 * Double(index) / Double(files.count)
            SystemLogManager.shared.log("[DDI] 下载 \(variant.displayName) 资源 \(index + 1)/\(files.count): \(filename)", level: .info, tag: "DDI")
            try await downloadAsset(filename: filename, variant: variant, destination: destination)
            progress = 0.05 + 0.8 * Double(index + 1) / Double(files.count)
        }

        for filename in files {
            let url = dir.appendingPathComponent(filename)
            guard Self.isValidAsset(at: url, filename: filename) else {
                throw Self.makeError("DDI 资源文件校验失败：\(filename)")
            }
        }
        return dir
    }

    /// 构建下载候选：官方 R2 镜像（国内最快）→ 当前 GitHub 加速节点 → GitHub 直连 → jsDelivr → 其余加速节点兜底
    private func downloadCandidateURLs(path: String) -> [URL] {
        var urls: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL?) {
            guard let url else { return }
            let key = url.absoluteString
            guard !key.isEmpty, seen.insert(key).inserted else { return }
            urls.append(url)
        }

        // 1. 官方 R2 镜像（update.gnoix.com/ddi，与 doronz88 仓库同结构，国内免代理直连）
        add(URL(string: "https://update.gnoix.com/ddi/\(path)"))

        // 2. GitHub 原链 + 应用内 GitHub 加速节点体系
        if let rawGitHub = URL(string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/\(path)") {
            add(GitHubAccelerationHelper.acceleratedURL(for: rawGitHub))
            add(rawGitHub)
            // 3. jsDelivr CDN 兜底
            add(URL(string: "https://cdn.jsdelivr.net/gh/doronz88/DeveloperDiskImage@main/\(path)"))
            // 4. 其余加速节点兜底（限制数量避免塞满超时预算）
            for node in GitHubAccelerationHelper.availableNodes.prefix(6) {
                add(GitHubAccelerationHelper.acceleratedURL(for: rawGitHub, node: node))
            }
        }
        return urls
    }

    private func downloadAsset(filename: String, variant: GnoixDDIImageVariant, destination: URL) async throws {
        let path = "PersonalizedImages/\(variant.rawValue)/\(filename)"
        let candidates = downloadCandidateURLs(path: path)
        let minSize = Self.minimumAssetSize(filename: filename)
        var lastError: Error?

        for url in candidates {
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 15
                let (tempURL, response) = try await Self.downloadSession.download(for: request)
                defer { try? FileManager.default.removeItem(at: tempURL) }
                guard let http = response as? HTTPURLResponse else {
                    throw Self.makeError("\(filename): 无效的下载响应")
                }
                guard (200..<300).contains(http.statusCode) else {
                    throw Self.makeError("\(filename): HTTP \(http.statusCode)")
                }
                let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                guard size >= minSize else {
                    throw Self.makeError("\(filename): 文件大小异常 (\(size) bytes)")
                }
                let parent = destination.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: tempURL, to: destination)
                NSLog("[DDI] ✅ 已从 %@ 下载 %@ (%llu bytes)", url.host ?? url.absoluteString, filename, size)
                SystemLogManager.shared.log("[DDI] 已下载 \(filename)（来源：\(url.host ?? url.absoluteString)，\(size) bytes）", level: .info, tag: "DDI")
                return
            } catch {
                lastError = error
                let detail = error.localizedDescription
                NSLog("[DDI] ⚠️ 从 %@ 下载 %@ 失败: %@", url.absoluteString, filename, detail)
                SystemLogManager.shared.log("[DDI] 下载源 \(url.host ?? url.absoluteString) 失败（\(filename)）：\(detail)", level: .warn, tag: "DDI")
            }
        }
        let detail = lastError?.localizedDescription ?? "未知错误"
        throw Self.makeError("\(filename) 下载失败（R2 镜像 / GitHub 加速 / jsDelivr 均不可用）：\(detail)")
    }

    // MARK: - 工具方法

    private static func supportsCurrentSystem() -> Bool {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return version.majorVersion > 17 || (version.majorVersion == 17 && version.minorVersion >= 4)
    }

    private static func cacheKey(for pairing: PairingFile, variant: GnoixDDIImageVariant) -> String {
        "\(pairing.udid)|\(variant.rawValue)|\(ProcessInfo.processInfo.operatingSystemVersionString)"
    }

    private static func minimumAssetSize(filename: String) -> UInt64 {
        switch filename {
        case "Image.dmg":
            return 1_000_000
        case "BuildManifest.plist":
            return 512
        case "Image.dmg.trustcache":
            return 64
        case "Image.dmg.root_hash":
            return 16
        case "Image.dmg.cryptex_info":
            return 32
        default:
            return 1
        }
    }

    private static func isValidAsset(at url: URL, filename: String) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.uint64Value else {
            return false
        }
        return size >= minimumAssetSize(filename: filename)
    }

    private static func runBlocking<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) {
            try work()
        }.value
    }

    private static func readableError(_ error: Error) -> String {
        let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.lowercased().contains("pairing") || raw.lowercased().contains("配对") {
            return raw
        }
        return raw.isEmpty ? "未知错误" : raw
    }

    private static func makeError(_ message: String) -> NSError {
        NSError(domain: "GnoixDeveloperDiskImage", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
