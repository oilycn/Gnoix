//
//  AppUpdateService.swift
//  Gnoix
//
//  基于官方主站 (gnoix.com) 与私有家庭服务器的在线版本检查、极速直链下载、Apple ID 自动重签与本地无缝覆盖安装引擎
//

import Foundation
import GnoixPluginKit
import UIKit
import MediaPlayer
import AVFoundation
import Combine
import CryptoKit

private func sha256Hex(of fileURL: URL) throws -> String {
    let file = try FileHandle(forReadingFrom: fileURL)
    defer { try? file.close() }

    var hasher = SHA256()
    while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// 官方与私有服务标准更新响应模型 (如 https://gnoix.com/version.json)
public struct ServerVersionResponse: Codable {
    public let version: String
    public let build: Int?
    public let title: String?
    public let releaseDate: String?
    public let fileSize: Int64?
    public let customSizeText: String?
    public let ipaFileName: String?
    public let downloadURL: String
    public let changelog: [String]?
    public let backupDownloadUrls: [String]?
    public let isTelegramAttachment: Bool?
    public let telegramPostURL: String?
    public let sha256: String?
    public let isBeta: Bool?
    /// 可选：服务端显式提供的 GitHub Release 资产直链；缺失时客户端按版本号自动拼装。
    public let githubDownloadURL: String?
    /// 可选：GitHub Release 页面地址。
    public let githubReleaseURL: String?
    
    public init(
        version: String,
        build: Int? = nil,
        title: String? = nil,
        releaseDate: String? = nil,
        fileSize: Int64? = nil,
        customSizeText: String? = nil,
        ipaFileName: String? = nil,
        downloadURL: String,
        changelog: [String]? = nil,
        backupDownloadUrls: [String]? = nil,
        isTelegramAttachment: Bool? = nil,
        telegramPostURL: String? = nil,
        sha256: String? = nil,
        isBeta: Bool? = nil,
        githubDownloadURL: String? = nil,
        githubReleaseURL: String? = nil
    ) {
        self.version = version
        self.build = build
        self.title = title
        self.releaseDate = releaseDate
        self.fileSize = fileSize
        self.customSizeText = customSizeText
        self.ipaFileName = ipaFileName
        self.downloadURL = downloadURL
        self.changelog = changelog
        self.backupDownloadUrls = backupDownloadUrls
        self.isTelegramAttachment = isTelegramAttachment
        self.telegramPostURL = telegramPostURL
        self.sha256 = sha256
        self.isBeta = isBeta
        self.githubDownloadURL = githubDownloadURL
        self.githubReleaseURL = githubReleaseURL
    }
    
    enum CodingKeys: String, CodingKey {
        case version
        case build
        case title
        case releaseDate
        case fileSize
        case customSizeText
        case ipaFileName
        case downloadURL
        case changelog
        case backupDownloadUrls
        case isTelegramAttachment
        case telegramPostURL
        case sha256
        case isBeta
        case githubDownloadURL
        case githubReleaseURL
    }
}

/// 应用更新发布通道
public enum UpdateChannel: String, CaseIterable, Identifiable {
    case release = "release" // 官方正式版 (Cloudflare R2 极速直连)
    case beta = "beta"       // 官方测试版 (Cloudflare R2 极速直连)
    
    public var id: String { rawValue }
    
    public var title: String {
        switch self {
        case .release: return "正式版"
        case .beta: return "测试版"
        }
    }
}

/// 解析后的轻量更新信息
public struct AppUpdateInfo: Equatable {
    public let version: String
    public let title: String
    public let changelog: String
    public let releaseDate: String
    public let downloadURL: URL
    public let fileSize: Int64
    public let customSizeText: String?
    public let ipaFileName: String
    public let backupDownloadUrls: [String]
    public let isTelegramAttachment: Bool
    public let telegramPostURL: URL?
    public let sha256: String?
    public let isBetaBuild: Bool
    /// GitHub Release 页面（用于弹窗中的「查看 Release」入口）
    public let githubReleaseURL: URL?
    
    public var formattedFileSize: String {
        if let custom = customSizeText, !custom.isEmpty {
            return custom
        }
        guard fileSize > 0 else { return "约 42 MB" }
        let mb = Double(fileSize) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mb)
    }
}

/// 全局应用更新服务
@MainActor
public final class AppUpdateService: NSObject, ObservableObject {
    public static let shared = AppUpdateService()
    
    // Telegram 发布频道配置 (默认 @GnoixRelease，国内免翻多镜像极速直连)
    public static let defaultTelegramChannelName = "GnoixRelease"
    public static var telegramChannelURL: String {
        "https://t.me/\(shared.telegramChannelName)"
    }
    
    private let customTelegramChannelKey = "gnoix_custom_telegram_update_channel"
    
    /// Telegram 发布频道名称 (纯用户名，例如 GnoixRelease，支持在设置中自定义)
    public var telegramChannelName: String {
        get {
            let custom = UserDefaults.standard.string(forKey: customTelegramChannelKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if custom.isEmpty {
                return Self.defaultTelegramChannelName
            }
            return custom
                .replacingOccurrences(of: "https://t.me/s/", with: "")
                .replacingOccurrences(of: "https://t.me/", with: "")
                .replacingOccurrences(of: "@", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        }
        set {
            let cleaned = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "https://t.me/s/", with: "")
                .replacingOccurrences(of: "https://t.me/", with: "")
                .replacingOccurrences(of: "@", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            if cleaned.isEmpty || cleaned == Self.defaultTelegramChannelName {
                UserDefaults.standard.removeObject(forKey: customTelegramChannelKey)
            } else {
                UserDefaults.standard.set(cleaned, forKey: customTelegramChannelKey)
            }
            objectWillChange.send()
        }
    }
    
    public var telegramWebPreviewURL: URL? {
        URL(string: "https://t.me/s/\(telegramChannelName)")
    }
    
    @Published public var isChecking: Bool = false
    @Published public var isDownloading: Bool = false
    @Published public var isSigningAndInstalling: Bool = false
    @Published public var downloadProgress: Double = 0.0
    @Published public var downloadSpeedText: String = ""
    @Published public var installProgress: Double = 0.0
    @Published public var installStatusText: String = ""
    @Published public var statusMessage: String = ""
    @Published public var currentLineName: String = "官方高速直链"
    
    @Published public var updateInfo: AppUpdateInfo? = nil
    @Published public var hasNewVersion: Bool = false
    @Published public var showingUpdateSheet: Bool = false
    @Published public var lastCheckDate: Date? = nil
    
    // 用户偏好
    private let autoCheckKey = "gnoix_auto_check_update_enabled"
    private let lastIgnoredVersionKey = "gnoix_ignored_update_version"
    private let updateChannelKey = "gnoix_update_channel_mode_v1"
    
    /// 更新检查通道：正式版 (Telegram) vs 测试版 (GitHub Releases)
    public var updateChannel: UpdateChannel {
        get {
            let val = UserDefaults.standard.string(forKey: updateChannelKey) ?? UpdateChannel.release.rawValue
            return UpdateChannel(rawValue: val) ?? .release
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: updateChannelKey)
            objectWillChange.send()
        }
    }
    
    /// 本次应用会话（打开后）是否已经自动检测过，确保仅在打开后检测一次
    private var hasAutoCheckedInCurrentSession: Bool = false
    
    public var isAutoCheckEnabled: Bool {
        get { UserDefaults.standard.object(forKey: autoCheckKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: autoCheckKey) }
    }
    
    public var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }
    
    public var currentBuildNumber: Int {
        let bStr = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return Int(bStr) ?? 0
    }
    
    private var downloadTask: URLSessionDataTask?
    private var downloadSession: URLSession?
    private var verificationTask: Task<Void, Never>?
    private var verificationID: UUID?
    private var downloadStartTime: Date?
    private var lastBytesWritten: Int64 = 0
    private var currentSessionBytesWritten: Int64 = 0
    private var currentPartFileURL: URL?
    
    private override init() {
        super.init()
    }
    
    // MARK: - 1. 检查新版本
    
    /// 检查更新
    /// - Parameters:
    ///   - isManual: 是否为用户主动点击（手动点击在无更新时会提示，后台静默检查无更新时不打扰）
    public func checkForUpdates(isManual: Bool = false) async {
        // 🌟 严格限制：打开应用后自动检查仅执行一次，避免频繁反复请求打扰用户
        if !isManual {
            guard !hasAutoCheckedInCurrentSession else { return }
            hasAutoCheckedInCurrentSession = true
        }
        
        guard !isChecking && !isDownloading else { return }
        
        isChecking = true
        statusMessage = "正在连接官方极速更新云 (update.gnoix.com)..."
        defer {
            isChecking = false
            lastCheckDate = Date()
        }
        
        do {
            let res: ServerVersionResponse?
            let channel = updateChannel
            
            // 默认第一优先级直连 Cloudflare R2 极速云 (0 流量费，秒级直连，无封锁风险)
            if let r2Resp = try? await fetchFromR2() {
                res = r2Resp
            } else {
                statusMessage = "正在连接备用更新通道..."
                res = try await fetchLatestVersion()
            }
            
            if let res = res {
                // 提取版本号（去除开头的 'v' 或 'V'）
                let remoteVersion = res.version.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
                let localVersion = currentVersion
                
                let isNewer = compareVersion(remoteVersion, isNewerThan: localVersion)
                
                // 核心约定：测试版保持版本号不变 (如 1.2.28)，以 Build 号 (如 39 -> 40) 精准判断更新
                let remoteBuild = res.build ?? 0
                let localBuild = currentBuildNumber
                
                let isSameVersion = (remoteVersion == localVersion)
                let remoteIsBeta = (res.isBeta ?? false)
                // 通道隔离：
                // - 正式版通道只接受 isBeta != true 的正式发布；R2 被测试版覆盖时绝不把测试版当正式更新推送。
                // - 测试版通道同时接受新版本与同版本更高 Build 的测试构建。
                let channelAllowsRemote: Bool
                switch channel {
                case .release:
                    channelAllowsRemote = !remoteIsBeta
                case .beta:
                    channelAllowsRemote = true
                }
                let isBetaUpdateAvailable = (channel == .beta) && isSameVersion && (remoteBuild > localBuild)
                let shouldPromptUpdate = channelAllowsRemote && (isNewer || isBetaUpdateAvailable)
                if remoteIsBeta || isBetaUpdateAvailable {
                    NSLog("[AppUpdateService] 更新通道=%@，远端 v%@ (Build %d)，isBeta=%d，isNewer=%d，允许提示=%d",
                          channel.title, remoteVersion, remoteBuild, remoteIsBeta ? 1 : 0, isNewer ? 1 : 0, shouldPromptUpdate ? 1 : 0)
                }
                
                guard let downloadURL = URL(string: res.downloadURL) else {
                    if isManual {
                        showNoticeAlert(title: "安装包地址无效", message: "获取到的下载地址格式无效: \(res.downloadURL)")
                    }
                    return
                }
                
                let changelogText: String
                if let list = res.changelog, !list.isEmpty {
                    changelogText = list.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
                } else {
                    changelogText = "包含稳定性提升与细节改进。"
                }
                
                let title = res.title ?? ((remoteIsBeta || isBetaUpdateAvailable) ? "Gnoix v\(remoteVersion) (Build \(remoteBuild)) 测试更新" : "Gnoix v\(remoteVersion)")
                let dateStr = res.releaseDate ?? ""
                let size = res.fileSize ?? 0
                let ipaName = res.ipaFileName ?? "Gnoix.ipa"
                let isAttachment = res.isTelegramAttachment ?? (downloadURL.host?.contains("t.me") == true)
                let postURL = res.telegramPostURL != nil ? URL(string: res.telegramPostURL!) : nil
                
                let remoteSha = (res.sha256 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

                // GitHub Release 作为正式版/测试版的通用备用下载源。
                // 服务端未显式给 githubDownloadURL 时，按 vX.Y.Z / Gnoix_vX.Y.Z.ipa 自动拼装。
                let explicitGitHub = res.githubDownloadURL?.trimmingCharacters(in: .whitespacesAndNewlines)
                let autoGitHub = GnoixGitHubLinks.releaseDownloadURL(version: remoteVersion, fileName: ipaName)?.absoluteString
                let githubDownload = (explicitGitHub?.isEmpty == false ? explicitGitHub : autoGitHub)

                var backupUrls = res.backupDownloadUrls ?? []
                if let gh = githubDownload, !gh.isEmpty,
                   !backupUrls.contains(where: { $0.caseInsensitiveCompare(gh) == .orderedSame }) {
                    backupUrls.append(gh)
                }

                let githubReleasePage = res.githubReleaseURL
                    .flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    ?? GnoixGitHubLinks.releasePageURL(version: remoteVersion)

                let info = AppUpdateInfo(
                    version: remoteVersion,
                    title: title,
                    changelog: changelogText,
                    releaseDate: dateStr,
                    downloadURL: downloadURL,
                    fileSize: size,
                    customSizeText: res.customSizeText,
                    ipaFileName: ipaName,
                    backupDownloadUrls: backupUrls,
                    isTelegramAttachment: isAttachment,
                    telegramPostURL: postURL,
                    sha256: remoteSha.isEmpty ? nil : remoteSha,
                    isBetaBuild: remoteIsBeta || isBetaUpdateAvailable,
                    githubReleaseURL: githubReleasePage
                )
                
                self.updateInfo = info
                self.hasNewVersion = shouldPromptUpdate
                
                if shouldPromptUpdate {
                    let ignoredVersion = UserDefaults.standard.string(forKey: lastIgnoredVersionKey) ?? ""
                    let ignoredKey = isBetaUpdateAvailable ? "beta_\(remoteVersion)_b\(remoteBuild)" : remoteVersion
                    if isManual || ignoredVersion != ignoredKey {
                        self.showingUpdateSheet = true
                    }
                } else if isManual {
                    let sourceDesc = "官方极速云 (update.gnoix.com)"
                    showNoticeAlert(title: "已是最新版本", message: "已连接 \(sourceDesc)。\n当前安装版本 v\(localVersion) (Build \(localBuild)) 已是最新。")
                }
            } else {
                self.hasNewVersion = false
                if isManual {
                    let sourceDesc = "官方极速云 (update.gnoix.com)"
                    showNoticeAlert(
                        title: "已是最新版本",
                        message: "已连接 \(sourceDesc)。\n当前安装版本 v\(currentVersion) 已是最新版。"
                    )
                }
            }
        } catch {
            NSLog("[AppUpdateService] 检查更新失败: %@", error.localizedDescription)
            if isManual {
                let channelDesc = "官方更新服务器 (update.gnoix.com)"
                showNoticeAlert(
                    title: "连接更新失败",
                    message: "无法连接至 \(channelDesc)。\n错误: \(error.localizedDescription)"
                )
            }
        }
    }
    
    // MARK: - 2. 流式下载新版 IPA (国内极速 CDN 优先 & 智能切线)
    
    public struct CandidateDownloadLine: Sendable {
        public let name: String
        public let url: URL
    }
    
    private var currentCandidates: [CandidateDownloadLine] = []
    private var currentCandidateIndex: Int = 0
    private var speedCheckTimer: Timer?
    
    public func startDownloadAndInstall() {
        guard let info = updateInfo, !isDownloading else { return }
        
        Task {
            // 前置检查 1: 检查是否已配置签名方式 (Apple ID 或独立证书)
            let isAppleLoggedIn = AutoSignManager.shared.isLoggedInApple || !AutoSignManager.shared.config.appleID.isEmpty
            let hasCustomCert = AutoSignManager.shared.hasCustomCertificate
            guard isAppleLoggedIn || hasCustomCert else {
                showNoticeAlert(
                    title: "未配置签名凭据",
                    message: "更新安装需要使用您的 Apple ID 重新签名。\n请先前往【自动签名】页面登录 Apple ID 后再点击更新。"
                )
                return
            }
            
            // 前置检查 2: 免费 Apple ID 模式提醒
            if !hasCustomCert {
                let hasPairing = AutoSignManager.shared.pairingFile?.hasValidCredentials == true
                if !hasPairing {
                    NSLog("[AppUpdateService] 提示: 当前未导入设备配对文件，更新完成后将支持导出已签安装包或通过本地 OTA 尝试安装")
                }
            }
            
            // 通道就绪，正式开始下载流程 (国内高速镜像优先，支持跨线路断点续传)
            self.isDownloading = true
            self.downloadStartTime = Date()
            self.lastBytesWritten = 0
            self.currentSessionBytesWritten = 0
            
            let partURL = self.preparePartFileURL(for: info)
            self.currentPartFileURL = partURL
            let existingBytes = self.fileSize(at: partURL)
            if existingBytes > 0 {
                let existingMB = Double(existingBytes) / (1024.0 * 1024.0)
                self.downloadSpeedText = String(format: "发现未完成缓存 %.1f MB，正在断点续传...", existingMB)
                self.statusMessage = "正在恢复断点续传..."
            } else {
                self.downloadProgress = 0.0
                self.downloadSpeedText = "通道就绪，正在接入国内极速节点..."
                self.statusMessage = "正在连接高速节点..."
            }
            
            self.currentCandidates = makeCandidateDownloadURLs(originalURL: info.downloadURL, backupUrls: info.backupDownloadUrls)
            self.currentCandidateIndex = 0
            startDownloadCurrentCandidate()
        }
    }
    
    /// 用户手动或系统自动切换下一条加速线路
    public func switchToNextLine() {
        guard isDownloading, verificationTask == nil, !currentCandidates.isEmpty else { return }
        let nextIndex = currentCandidateIndex + 1
        NSLog("[AppUpdateService] 用户或超时主动切换加速线路: %ld -> %ld", currentCandidateIndex, nextIndex)
        stopCurrentDownloadTask()
        if nextIndex < currentCandidates.count {
            currentCandidateIndex = nextIndex
            startDownloadCurrentCandidate()
        } else {
            // 尝试完毕所有线路后，向用户汇报错误而不是无限死循环
            isDownloading = false
            statusMessage = "所有下载地址均未能获取更新包"
            showNoticeAlert(
                title: "下载失败",
                message: "所有尝试的下载地址都未能获取安装包。请检查网络后重试；如果仍然失败，请确认该版本已发布且「\(updateInfo?.ipaFileName ?? "Gnoix.ipa")」已上传到更新源。"
            )
        }
    }
    
    private func makeCandidateDownloadURLs(originalURL: URL, backupUrls: [String] = []) -> [CandidateDownloadLine] {
        var list: [CandidateDownloadLine] = []
        var addedUrls = Set<String>()

        func add(_ url: URL, name: String) {
            let key = url.absoluteString
            guard !key.isEmpty, !addedUrls.contains(key) else { return }
            addedUrls.insert(key)
            list.append(CandidateDownloadLine(name: name, url: url))
        }

        // GitHub Release 资产：按用户当前选择的节点优先，随后遍历所有已配置加速节点与官方直连。
        func addGitHubCandidates(_ url: URL) {
            let current = GitHubAccelerationHelper.currentNode
            add(GitHubAccelerationHelper.acceleratedURL(for: url), name: "当前主选线路 (\(current.name))")

            for node in GitHubAccelerationHelper.availableNodes {
                let candidate = GitHubAccelerationHelper.acceleratedURL(for: url, node: node)
                let name = node.isDirect
                    ? "GitHub 官方直连"
                    : "\(node.name) (\(node.desc.isEmpty ? node.name : node.desc))"
                add(candidate, name: name)
            }
        }

        if GitHubAccelerationHelper.isGitHubURL(originalURL.absoluteString) {
            addGitHubCandidates(originalURL)
        } else {
            add(originalURL, name: "官方直连 (\(originalURL.host ?? "主线路"))")
        }

        // 依次加载备用节点；GitHub 备用链接同样展开全部加速节点，坚决剔除 t.me / telegram.org。
        for (idx, bStr) in backupUrls.enumerated() {
            let low = bStr.lowercased()
            if low.contains("t.me") || low.contains("telegram.org") {
                continue
            }
            guard let bUrl = URL(string: bStr) else { continue }
            if GitHubAccelerationHelper.isGitHubURL(bStr) {
                addGitHubCandidates(bUrl)
            } else {
                add(bUrl, name: "备用线路 (\(bUrl.host ?? "节点 \(idx + 1)"))")
            }
        }

        return list
    }
    
    private func appUpdatesDirectory() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("AppUpdates", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        return dir
    }

    private func preparePartFileURL(for info: AppUpdateInfo) -> URL {
        let dir = appUpdatesDirectory()
        let safeVer = info.version.replacingOccurrences(of: "/", with: "_")
        let targetName = "Gnoix_Update_\(safeVer)_\(info.isBetaBuild ? "beta" : "rel").ipa.part"
        if let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for file in contents where file.pathExtension == "part" && file.lastPathComponent != targetName {
                try? FileManager.default.removeItem(at: file)
            }
        }
        return dir.appendingPathComponent(targetName)
    }

    private func fileSize(at url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64 else {
            return 0
        }
        return max(0, size)
    }

    private func startDownloadCurrentCandidate() {
        guard currentCandidateIndex < currentCandidates.count else {
            isDownloading = false
            statusMessage = "所有下载节点均连接失败"
            showNoticeAlert(
                title: "下载失败",
                message: "所有镜像下载地址均尝试失败。\n请检查网络连接或稍后重试。"
            )
            return
        }
        
        let candidate = currentCandidates[currentCandidateIndex]
        let partURL: URL = {
            if let existing = self.currentPartFileURL { return existing }
            if let info = self.updateInfo {
                let url = self.preparePartFileURL(for: info)
                self.currentPartFileURL = url
                return url
            }
            let fallback = self.appUpdatesDirectory().appendingPathComponent("Gnoix_Update_current.ipa.part")
            self.currentPartFileURL = fallback
            return fallback
        }()
        let existingBytes = self.fileSize(at: partURL)
        
        self.currentLineName = candidate.name
        if existingBytes > 0 {
            let mb = Double(existingBytes) / (1024.0 * 1024.0)
            self.statusMessage = String(format: "正在通过「%@」断点续传 (已缓存 %.1f MB)...", candidate.name, mb)
            NSLog("[AppUpdateService] 尝试从线路 [%@] 断点续传 (offset=%lld): %@", candidate.name, existingBytes, candidate.url.absoluteString)
        } else {
            self.statusMessage = "正在通过「\(candidate.name)」下载..."
            NSLog("[AppUpdateService] 尝试从线路 [%@] 下载: %@", candidate.name, candidate.url.absoluteString)
        }
        
        self.downloadStartTime = Date()
        self.lastBytesWritten = existingBytes
        self.currentSessionBytesWritten = 0
        
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20.0
        config.timeoutIntervalForResource = 600.0
        
        let delegate = ResumableDownloadDelegate(
            partFileURL: partURL,
            existingBytes: existingBytes,
            onProgress: { [weak self] progress, totalBytesOnDisk, totalExpectedBytes, sessionBytes in
                guard let self = self else { return }
                self.downloadProgress = progress
                self.currentSessionBytesWritten = sessionBytes
                self.calculateSpeed(
                    bytesWritten: totalBytesOnDisk,
                    totalBytes: totalExpectedBytes,
                    sessionBytesWritten: sessionBytes
                )
            },
            onComplete: { [weak self] savedURL, httpStatusCode, error in
                guard let self = self else { return }
                self.speedCheckTimer?.invalidate()
                self.speedCheckTimer = nil
                
                // 1. 如果是用户取消或切换线路引起的取消，保留 .part 文件并忽略后续处理
                if let err = error as? URLError, err.code == .cancelled {
                    NSLog("[AppUpdateService] 节点 [%@] 已被主动取消或切线中断，已保留断点缓存", candidate.name)
                    return
                }
                if let nsErr = error as NSError?, nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                    NSLog("[AppUpdateService] 节点 [%@] 任务已取消，已保留断点缓存", candidate.name)
                    return
                }
                
                // 2. 416 Range 越界：清理异常 .part 后从头重试当前节点
                if httpStatusCode == 416 {
                    NSLog("[AppUpdateService] 节点 [%@] 返回 HTTP 416，清理异常缓存并从头重试...", candidate.name)
                    try? FileManager.default.removeItem(at: partURL)
                    self.stopCurrentDownloadTask()
                    self.startDownloadCurrentCandidate()
                    return
                }
                
                // 3. 检查 HTTP 状态码是否为 200/206
                if let code = httpStatusCode, (code < 200 || code >= 300) {
                    NSLog("[AppUpdateService] 节点 [%@] 响应异常 (HTTP %ld)，保留断点切换下一线路...", candidate.name, code)
                    self.stopCurrentDownloadTask()
                    self.currentCandidateIndex += 1
                    self.startDownloadCurrentCandidate()
                    return
                }
                
                // 4. 网络或传输错误（保留已下载的 .part 断点，切线续传）
                if let error = error {
                    NSLog("[AppUpdateService] 节点 [%@] 下载中断: %@，保留断点切换下一节点...", candidate.name, error.localizedDescription)
                    self.stopCurrentDownloadTask()
                    self.currentCandidateIndex += 1
                    self.startDownloadCurrentCandidate()
                    return
                }
                
                guard let savedURL = savedURL else {
                    self.stopCurrentDownloadTask()
                    self.currentCandidateIndex += 1
                    self.startDownloadCurrentCandidate()
                    return
                }
                
                // 检查下载文件大小：如果小于 1MB，通常是 404 网页或错误文本，绝非 IPA 安装包
                if let attrs = try? FileManager.default.attributesOfItem(atPath: savedURL.path),
                   let fileSize = attrs[.size] as? Int64, fileSize < 1024 * 1024 {
                    NSLog("[AppUpdateService] 节点 [%@] 下载产物仅 %lld 字节，判定为无效文件/404页面", candidate.name, fileSize)
                    try? FileManager.default.removeItem(at: savedURL)
                    self.stopCurrentDownloadTask()
                    self.currentCandidateIndex += 1
                    self.startDownloadCurrentCandidate()
                    return
                }
                
                // 发布元数据提供 SHA-256 时，校验通过后才交给签名与安装流程。
                let expectedSHA256 = self.updateInfo?.sha256
                self.statusMessage = expectedSHA256 == nil
                    ? "下载完成，正在准备安装..."
                    : "下载完成，正在校验安装包..."
                self.downloadSpeedText = expectedSHA256 == nil
                    ? "发布信息未提供 SHA-256"
                    : "正在校验文件完整性"
                self.verificationTask?.cancel()
                let verificationID = UUID()
                self.verificationID = verificationID
                self.verificationTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        if let expectedSHA256, !expectedSHA256.isEmpty {
                            let normalizedExpected = expectedSHA256.lowercased()
                            guard normalizedExpected.count == 64,
                                  normalizedExpected.allSatisfy({ $0.isHexDigit }) else {
                                throw UpdateVerificationError.invalidChecksumMetadata
                            }
                            let actualSHA256 = try await Task.detached(priority: .utility) {
                                try sha256Hex(of: savedURL)
                            }.value
                            try Task.checkCancellation()
                            guard actualSHA256 == normalizedExpected else {
                                throw UpdateVerificationError.checksumMismatch
                            }
                        }

                        try Task.checkCancellation()
                        guard self.verificationID == verificationID else {
                            try? FileManager.default.removeItem(at: savedURL)
                            return
                        }
                        self.verificationID = nil
                        self.verificationTask = nil
                        self.currentPartFileURL = nil
                        self.handleDownloadFinished(savedURL: savedURL)
                    } catch {
                        guard self.verificationID == verificationID else {
                            try? FileManager.default.removeItem(at: savedURL)
                            return
                        }
                        self.verificationID = nil
                        self.verificationTask = nil
                        self.currentPartFileURL = nil
                        self.isDownloading = false
                        self.downloadProgress = 0
                        try? FileManager.default.removeItem(at: savedURL)
                        if error is CancellationError { return }
                        self.statusMessage = "更新包校验失败，未开始安装"
                        NSLog("[AppUpdateService] 更新包 SHA-256 校验失败: %@", error.localizedDescription)
                        self.showNoticeAlert(
                            title: "更新包校验失败",
                            message: "下载的 IPA 与发布校验值不一致，已删除该文件且不会安装。请重新检查更新或稍后重试。"
                        )
                    }
                }
            }
        )
        
        var request = URLRequest(url: candidate.url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if existingBytes > 0 {
            request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
        }
        
        self.downloadSession = URLSession(configuration: config, delegate: delegate, delegateQueue: .main)
        self.downloadTask = self.downloadSession?.dataTask(with: request)
        self.downloadTask?.resume()
        
        // 启动低速守护：如果 8 秒内本线路新增接收低于 300KB (传输卡死) 则自动平滑换线续传
        self.speedCheckTimer?.invalidate()
        self.speedCheckTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            Task { @MainActor in
                if self.isDownloading && self.currentSessionBytesWritten < 300 * 1024 && self.currentCandidates.count > 1 {
                    NSLog("[AppUpdateService] 当前节点 [%@] 8秒内新增传输停滞或过慢 (%lld B)，自动切换下一节点断点续传...", candidate.name, self.currentSessionBytesWritten)
                    self.switchToNextLine()
                }
            }
        }
    }
    
    private func stopCurrentDownloadTask() {
        speedCheckTimer?.invalidate()
        speedCheckTimer = nil
        downloadTask?.cancel()
        downloadTask = nil
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
    }

    private enum UpdateVerificationError: LocalizedError {
        case invalidChecksumMetadata
        case checksumMismatch

        var errorDescription: String? {
            switch self {
            case .invalidChecksumMetadata:
                return "发布元数据中的 SHA-256 格式无效"
            case .checksumMismatch:
                return "下载文件的 SHA-256 与发布元数据不一致"
            }
        }
    }
    
    public func cancelDownload() {
        stopCurrentDownloadTask()
        verificationTask?.cancel()
        verificationTask = nil
        verificationID = nil
        isDownloading = false
        downloadProgress = 0.0
        downloadSpeedText = ""
        statusMessage = "已取消下载"
    }
    
    private func calculateSpeed(bytesWritten: Int64, totalBytes: Int64, sessionBytesWritten: Int64) {
        self.lastBytesWritten = bytesWritten
        guard let start = downloadStartTime else { return }
        let duration = Date().timeIntervalSince(start)
        if duration > 0.5 {
            let speedBytesPerSec = Double(sessionBytesWritten) / duration
            let speedMB = speedBytesPerSec / (1024.0 * 1024.0)
            let downloadedMB = Double(bytesWritten) / (1024.0 * 1024.0)
            let totalMB = Double(totalBytes) / (1024.0 * 1024.0)
            
            if totalBytes > 0 {
                self.downloadSpeedText = String(format: "%.1f MB / %.1f MB (%.1f MB/s)", downloadedMB, totalMB, speedMB)
            } else {
                self.downloadSpeedText = String(format: "已下载 %.1f MB (%.1f MB/s)", downloadedMB, speedMB)
            }
            self.statusMessage = "正在高速下载最新安装包..."
        }
    }
    
    // MARK: - 3. 下载完成后交接给已登录 Apple ID 自动签名与安装
    
    private func handleDownloadFinished(savedURL: URL) {
        self.isDownloading = false
        self.isSigningAndInstalling = true
        self.installProgress = 0.08
        self.installStatusText = "下载完成，正在准备自动重签..."
        self.statusMessage = "下载完成！正在调用已登录 Apple ID 自动重签..."
        
        // 实时绑定并同步 AutoSignManager 的 progress 与 statusMessage 进度
        var cancellable: AnyCancellable? = nil
        cancellable = AutoSignManager.shared.$progress
            .combineLatest(AutoSignManager.shared.$statusMessage)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] p, msg in
                guard let self = self, self.isSigningAndInstalling else { return }
                let targetP = max(self.installProgress, max(0.08, p))
                self.installProgress = targetP
                if !msg.isEmpty {
                    self.installStatusText = msg
                    self.statusMessage = msg
                }
            }
        
        Task {
            // 更新必须沿用当前宿主自身的签名通道：
            // ID 签名宿主即使额外导入了 P12，自动更新也不得误切到 P12 通道覆盖安装；
            // 分发/P12 签名的宿主则继续走 P12。
            var hostSigningRoute: SigningRoute = {
                let manager = AutoSignManager.shared
                if let hostApp = manager.sideloadedApps.first(where: { $0.isHostApp }) {
                    let route = manager.signingRoute(for: hostApp)
                    if route != .automatic { return route }
                }
                return manager.isAdHocDirectSignMode ? .customCertificate : .appleID
            }()
            // 若宿主当前通道需要 P12 但用户已经移除 P12，则回退到可用的 Apple ID 通道（便于从误用 P12 更新后的宿主恢复 ID 签）
            if hostSigningRoute == .customCertificate,
               !AutoSignManager.shared.hasCustomCertificate,
               AutoSignManager.shared.isAppleIDSigningAvailable {
                hostSigningRoute = .appleID
            }
            // 更新前统一清理所有可能拖住旧宿主进程的后台活动（音乐、多任务/PiP、位置保活、残留 OTA 保活等）
            await HostUpdatePreparation.prepareForHostUpdate(stopVPN: false)

            // 更新必须沿用宿主自身 Team 对应的归属账号，避免在第二个账号活跃时误签成新实例
            let originalAccountEmail = AutoSignManager.shared.config.appleID.trimmingCharacters(in: .whitespacesAndNewlines)
            var switchedHostAccount = false
            if hostSigningRoute == .appleID,
               let hostTeam = SigningEngine.shared.getCurrentAppTeamIdentifier()?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hostTeam.isEmpty,
               let hostOwner = AppleAccountStore.shared.record(forTeamID: hostTeam),
               hostOwner.email.caseInsensitiveCompare(originalAccountEmail) != .orderedSame {
                switchedHostAccount = AutoSignManager.shared.switchActiveAppleAccount(email: hostOwner.email, silent: true)
                if switchedHostAccount {
                    NSLog("[AppUpdateService] 👤 宿主更新已自动切回宿主归属账号: %@ (Team: %@)", hostOwner.email, hostTeam)
                }
            }

            NSLog("[AppUpdateService] 🚀 正在沿用宿主原有签名通道自动更新 (%@): %@", hostSigningRoute.title, savedURL.path)
            let result = await AutoSignManager.shared.installExternalIPA(
                url: savedURL,
                keepExtensionsOverride: true,
                signingRouteOverride: hostSigningRoute
            )
            if switchedHostAccount && !originalAccountEmail.isEmpty {
                await MainActor.run {
                    _ = AutoSignManager.shared.switchActiveAppleAccount(email: originalAccountEmail, silent: true)
                }
            }
            
            cancellable?.cancel()
            cancellable = nil
            
            // 清理已下载的临时包
            try? FileManager.default.removeItem(at: savedURL)
            
            await MainActor.run {
                if result.success {
                    if let sha = self.updateInfo?.sha256, !sha.isEmpty {
                        UserDefaults.standard.set(sha, forKey: "gnoix_installed_build_sha256")
                    }
                    self.installProgress = 1.0
                    let usedCustomCertRoute = hostSigningRoute == .customCertificate
                    if usedCustomCertRoute {
                        // 1 年证书模式：本地 OTA 直装，本地 HTTP/HTTPS 服务器与后台保活持续运行，绝不自杀退出！
                        self.installStatusText = "🎉 签名就绪！正在弹出本地系统安装确认框..."
                        self.statusMessage = "🎉 请在弹窗中确认【安装】，本软件将保持持续运行与供流..."
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                            self.isSigningAndInstalling = false
                            self.showingUpdateSheet = false
                        }
                    } else {
                        // 7 天 Apple ID 签走 installation_proxy 隧道，此时底层已完成全量安装写入，可安全退出旧进程
                        self.installStatusText = "🎉 签名与安装就绪，即将自动关闭当前软件以完成覆盖..."
                        self.statusMessage = "🎉 桌面覆盖安装已完成，软件即将自动退出..."
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            self.isSigningAndInstalling = false
                            self.showingUpdateSheet = false
                            NSLog("[AppUpdateService] 🛑 宿主隧道覆盖安装已完成，自动安全退出旧版本应用 (exit 0)")
                            exit(0)
                        }
                    }
                } else {
                    self.isSigningAndInstalling = false
                    self.statusMessage = "自动签名安装失败: \(result.message)"
                    self.showNoticeAlert(title: "更新签名失败", message: result.message)
                }
            }
        }
    }
    
    public func ignoreCurrentVersion() {
        if let v = updateInfo?.version {
            UserDefaults.standard.set(v, forKey: lastIgnoredVersionKey)
        }
        showingUpdateSheet = false
    }
    
    // MARK: - 辅助网络解析与比较
    
    /// 从 GitHub Releases 检查测试版 (免 Telegram，直连/加速通道拉取)
    private func fetchFromGitHubReleases() async throws -> ServerVersionResponse? {
        let repo = "oilycn/Gnoix"
        let baseApi = "https://api.github.com/repos/\(repo)/releases"
        
        var endpoints: [String] = []
        var seenEP = Set<String>()
        
        // 1. 优先使用当前用户选中的加速节点
        let current = GitHubAccelerationHelper.currentNode
        if !current.isDirect && !current.prefix.isEmpty {
            let uStr = "\(current.prefix)\(baseApi)"
            endpoints.append(uStr)
            seenEP.insert(uStr)
        }
        
        // 2. 备用其他可用加速节点
        for node in GitHubAccelerationHelper.availableNodes {
            if !node.isDirect && !node.prefix.isEmpty {
                let uStr = "\(node.prefix)\(baseApi)"
                if !seenEP.contains(uStr) {
                    endpoints.append(uStr)
                    seenEP.insert(uStr)
                }
            }
        }
        
        // 3. 兜底直连
        if !seenEP.contains(baseApi) {
            endpoints.append(baseApi)
        }
        
        var rawData: Data? = nil
        var lastErr: Error? = nil
        
        for ep in endpoints {
            guard let url = URL(string: ep) else { continue }
            var req = URLRequest(url: url)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("Gnoix-iOS-App", forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 10.0
            
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    rawData = data
                    break
                }
            } catch {
                lastErr = error
            }
        }
        
        guard let data = rawData else {
            if let err = lastErr { throw err }
            return nil
        }
        
        guard let jsonArr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]], !jsonArr.isEmpty else {
            return nil
        }
        
        // 测试版模式：选取第一个最新的 Release（支持包含 prerelease 测试标签）
        guard let latestRelease = jsonArr.first else { return nil }
        
        guard let tagName = latestRelease["tag_name"] as? String else { return nil }
        let cleanVer = tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        let title = (latestRelease["name"] as? String) ?? "Gnoix v\(cleanVer) (测试版)"
        let body = (latestRelease["body"] as? String) ?? "最新测试版功能改进与错误修复。"
        let publishedAt = (latestRelease["published_at"] as? String) ?? ""
        
        // 查找以 .ipa 结尾的资产包
        let assets = (latestRelease["assets"] as? [[String: Any]]) ?? []
        guard let ipaAsset = assets.first(where: {
            let name = ($0["name"] as? String)?.lowercased() ?? ""
            return name.hasSuffix(".ipa")
        }) else {
            return nil
        }
        
        guard let rawDownloadURL = ipaAsset["browser_download_url"] as? String, !rawDownloadURL.isEmpty else {
            return nil
        }
        let size = (ipaAsset["size"] as? Int64) ?? 0
        let ipaFileName = (ipaAsset["name"] as? String) ?? "Gnoix.ipa"
        
        // 生成多节点加速下载直链
        let originalURL = URL(string: rawDownloadURL) ?? URL(fileURLWithPath: "/")
        let backupUrls = GitHubAccelerationHelper.availableNodes.compactMap { node -> String? in
            guard !node.isDirect else { return nil }
            return GitHubAccelerationHelper.acceleratedURL(for: originalURL, node: node).absoluteString
        }
        
        let changelogList = body.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { line -> String in
                var l = line
                if l.hasPrefix("•") || l.hasPrefix("-") || l.hasPrefix("*") {
                    l = String(l.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
                return l
            }
        
        return ServerVersionResponse(
            version: cleanVer,
            build: nil,
            title: title,
            releaseDate: String(publishedAt.prefix(10)),
            fileSize: size,
            customSizeText: nil,
            ipaFileName: ipaFileName,
            downloadURL: rawDownloadURL,
            changelog: changelogList,
            backupDownloadUrls: backupUrls,
            isTelegramAttachment: false,
            telegramPostURL: nil,
            githubDownloadURL: rawDownloadURL,
            githubReleaseURL: GnoixGitHubLinks.releasePageURL(version: cleanVer)?.absoluteString
        )
    }
    
    /// 从 Cloudflare R2 极速分发节点拉取官方标准更新元数据 (0流量费，毫秒级直连响应)
    public func fetchFromR2(url: URL = URL(string: "https://update.gnoix.com/version.json")!) async throws -> ServerVersionResponse? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 8.0
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("Gnoix-iOS-App", forHTTPHeaderField: "User-Agent")
        
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        
        let decoder = JSONDecoder()
        let serverResp = try decoder.decode(ServerVersionResponse.self, from: data)
        return serverResp
    }
    
    private func fetchLatestVersion() async throws -> ServerVersionResponse? {
        var lastError: Error? = nil
        var hasConnectedAnyMirror = false
        
        // 0. 最高优先级通道: Cloudflare R2 官方极速分发节点 (秒级直连，无任何封禁风险)
        if let r2URL = URL(string: "https://update.gnoix.com/version.json") {
            do {
                if let resp = try await fetchFromR2(url: r2URL) {
                    NSLog("[AppUpdateService] ✅ 成功通过 Cloudflare R2 极速分发通道获取最新版本: v%@", resp.version)
                    return resp
                }
            } catch {
                NSLog("[AppUpdateService] Cloudflare R2 极速通道访问异常，自动切换备用通道: %@", error.localizedDescription)
                lastError = error
            }
        }
        
        // 1. 备选通道: 专属极速加速通道 (tv.gnoix.com 独享节点，国内秒级直连，返回完整 HTML)
        if let proxyURL = URL(string: "https://tv.gnoix.com/https://t.me/s/\(telegramChannelName)") {
            do {
                let resp = try await fetchFromHTMLMirror(url: proxyURL)
                hasConnectedAnyMirror = true
                NSLog("[AppUpdateService] ✅ 成功通过专属加速通道 (tv.gnoix.com) 连接 Telegram 发布频道")
                return resp
            } catch {
                NSLog("[AppUpdateService] 专属加速通道 (tv.gnoix.com) 读取失败: %@", error.localizedDescription)
                lastError = error
            }
        }
        
        // 2. 备选通道: 官方 Web 预览 (海外网络或系统自带代理时直连)
        if let directURL = telegramWebPreviewURL {
            do {
                let resp = try await fetchFromHTMLMirror(url: directURL)
                hasConnectedAnyMirror = true
                NSLog("[AppUpdateService] ✅ 成功通过 Telegram 官方直连通道连接")
                return resp
            } catch {
                NSLog("[AppUpdateService] 官方直连通道读取失败: %@", error.localizedDescription)
                lastError = error
            }
        }
        
        if hasConnectedAnyMirror {
            return nil
        }
        
        if let err = lastError {
            throw err
        }
        return nil
    }
    
    /// 从 HTML 镜像或 Telegram 官方 Web 网页抓取并解析真实更新信息
    private func fetchFromHTMLMirror(url: URL) async throws -> ServerVersionResponse? {
        var request = URLRequest(url: url)
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.timeoutInterval = 12.0
        
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "TelegramUpdateError", code: code, userInfo: [NSLocalizedDescriptionKey: "无法访问 Telegram 频道网页 (HTTP \(code))"])
        }
        
        guard let html = String(data: data, encoding: .utf8) else {
            return nil
        }
        
        let rawBlocks = html.components(separatedBy: "tgme_widget_message_wrap")
        guard rawBlocks.count > 1 else {
            return nil
        }

        // 从最新的消息往回找 (倒序优先查找最新发布)
        for wrapHtml in rawBlocks.dropFirst().reversed() {
            guard let rawTextHtml = Self.firstRegexCapture(
                pattern: #"<div[^>]*class="[^"]*tgme_widget_message_text[^"]*"[^>]*>([\s\S]*?)</div>"#,
                in: wrapHtml
            ) else {
                continue
            }

            // 将 HTML 标签中的换行安全转换为真实的换行符，避免丢失换行导致日志坍缩
            let fullText = Self.decodeBasicHTMLEntities(
                rawTextHtml
                    .replacingOccurrences(of: "<br/>", with: "\n")
                    .replacingOccurrences(of: "<br>", with: "\n")
                    .replacingOccurrences(of: "<br />", with: "\n")
                    .replacingOccurrences(of: "</p>", with: "\n")
                    .replacingOccurrences(of: "</div>", with: "\n")
                    .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            ).trimmingCharacters(in: .whitespacesAndNewlines)

            guard !fullText.isEmpty else { continue }

            // 严谨提取版本号 (严禁将附件大小如 41.8 MB 误当成版本号)
            guard let version = extractVersion(from: fullText) else {
                continue
            }

            // 提取 Telegram 消息 Post ID (例如 "GnoixRelease/4")
            let postId = Self.firstRegexCapture(pattern: #"data-post="([^"]+)""#, in: wrapHtml) ?? ""
            let postURLString = !postId.isEmpty ? "https://t.me/\(postId)" : "https://t.me/\(telegramChannelName)"

            // 检测是否有 Telegram 原生文件附件 (如 Gnoix.ipa, 41.8 MB)
            var docTitle = ""
            var docSizeText = ""
            var docWrapHref = ""
            if let docBlock = Self.firstRegexCapture(
                pattern: #"(<a[^>]*class="[^"]*tgme_widget_message_document_wrap[^"]*"[^>]*>[\s\S]*?</a>)"#,
                in: wrapHtml
            ) {
                docWrapHref = Self.firstRegexCapture(pattern: #"href="([^"]+)""#, in: docBlock) ?? ""
                if let rawTitle = Self.firstRegexCapture(
                    pattern: #"class="[^"]*tgme_widget_message_document_title[^"]*"[^>]*>([\s\S]*?)<"#,
                    in: docBlock
                ) {
                    docTitle = Self.decodeBasicHTMLEntities(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if let rawExtra = Self.firstRegexCapture(
                    pattern: #"class="[^"]*tgme_widget_message_document_extra[^"]*"[^>]*>([\s\S]*?)<"#,
                    in: docBlock
                ) {
                    docSizeText = Self.decodeBasicHTMLEntities(rawExtra).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }

            // 提取页面与正文中包含的所有超链接
            var links: [String] = []
            for href in Self.allRegexCaptures(pattern: #"href="(https?://[^"]+)""#, in: wrapHtml) {
                let decoded = Self.decodeBasicHTMLEntities(href)
                if !links.contains(decoded) {
                    links.append(decoded)
                }
            }
            for rawURL in extractURLs(from: fullText) {
                if !links.contains(rawURL) {
                    links.append(rawURL)
                }
            }
            
            // 自动根据版本号智能构建 Cloudflare R2 官方极速下载直链 (免翻墙高速)
            let r2DirectURL = "https://update.gnoix.com/Gnoix_v\(version).ipa"
            let r2LatestURL = "https://update.gnoix.com/Gnoix_latest.ipa"
            
            // 寻找文本中的外部直接下载直链 (以 .ipa 结尾，且坚决排除任何 Telegram 域名)
            let directDownloadLink = links.first(where: {
                let low = $0.lowercased()
                let isExternal = !low.contains("t.me") && !low.contains("telegram.org")
                return isExternal && (low.contains(".ipa") || low.contains("/releases/download/"))
            }) ?? links.first(where: {
                let low = $0.lowercased()
                return !low.contains("t.me") && !low.contains("telegram.org") && (low.contains(".ipa") || low.contains("download"))
            })
            
            let finalDownloadURL: String
            if let direct = directDownloadLink {
                finalDownloadURL = direct
            } else {
                // 若 Telegram 消息正文中未附带外部直链或仅有 Telegram 附件，
                // 则根据版本号自动采用 Cloudflare R2 极速直链，实现应用内原地一键静默自动下载与无感重签安装！
                finalDownloadURL = r2DirectURL
            }
            
            var backupLinks: [String] = []
            if finalDownloadURL != r2LatestURL {
                backupLinks.append(r2LatestURL)
            }
            // 坚决彻底剔除所有 t.me 与 telegram.org，不作为任何下载备选
            for l in links {
                let low = l.lowercased()
                if low.contains("t.me") || low.contains("telegram.org") {
                    continue
                }
                if l != finalDownloadURL && !backupLinks.contains(l) {
                    backupLinks.append(l)
                }
            }
            
            let dateStr = Self.firstRegexCapture(pattern: #"<time[^>]*datetime="([^"]+)""#, in: wrapHtml) ?? ""
            let (title, changelog) = parseChangelog(from: fullText, version: version)
            let ipaName = !docTitle.isEmpty ? docTitle : "Gnoix_v\(version).ipa"
            
            return ServerVersionResponse(
                version: version,
                build: nil,
                title: title,
                releaseDate: formatDate(dateStr),
                fileSize: nil,
                customSizeText: docSizeText.isEmpty ? nil : docSizeText,
                ipaFileName: ipaName,
                downloadURL: finalDownloadURL,
                changelog: changelog,
                backupDownloadUrls: backupLinks,
                isTelegramAttachment: false,
                telegramPostURL: postURLString,
                githubDownloadURL: GnoixGitHubLinks.releaseDownloadURL(version: version, fileName: ipaName)?.absoluteString,
                githubReleaseURL: GnoixGitHubLinks.releasePageURL(version: version)?.absoluteString
            )
        }
        
        return nil
    }
    
    private func extractURLs(from text: String) -> [String] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        let matches = detector.matches(in: text, options: [], range: NSRange(location: 0, length: text.utf16.count))
        return matches.compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            return String(text[range])
        }
    }
    
    /// 严谨提取版本号：必须带有前缀标识（如 v1.1.3、版本 1.1.3），且排除后续跟有 MB/GB/KB 等存储单位的数字
    private func extractVersion(from text: String) -> String? {
        let pattern = #"(?:^|[\s\(\[\{<#])(?:Gnoix\s*)?(?:[vV]|版本\s*:?|version\s*:?)\s*([0-9]+(?:\.[0-9]+)+)(?!\s*(?:mb|gb|kb|b|m|g))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        if let match = regex.firstMatch(in: text, options: [], range: nsRange), match.numberOfRanges > 1 {
            if let range = Range(match.range(at: 1), in: text) {
                return String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }
    
    private func pickBestDownloadURL(from links: [String]) -> String? {
        // 1. 优先排除 t.me 的真实外部 .ipa 直链 (极速满速下载)
        if let ipa = links.first(where: { $0.lowercased().contains(".ipa") && !$0.contains("t.me") && !$0.contains("telegram.org") }) {
            return ipa
        }
        // 2. 包含 /releases/download/ 或 download 的外部下载直链
        if let dl = links.first(where: { ($0.contains("/releases/download/") || $0.contains("/download")) && !$0.contains("t.me") }) {
            return dl
        }
        // 3. 任何非 telegram 域名的外部 http(s) 直链
        if let ext = links.first(where: { !$0.contains("t.me") && !$0.contains("telegram.org") }) {
            return ext
        }
        // 4. 最后兜底才选 Telegram 站内附件卡片链接
        return links.first
    }
    
    private func parseChangelog(from text: String, version: String) -> (title: String, changelog: [String]) {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        
        let title = "Gnoix v\(version) 发布更新"
        var logs: [String] = []
        var recordingChangelog = false
        
        for line in lines {
            if line.contains("更新日志") || line.contains("更新内容") || line.lowercased().contains("changelog") {
                recordingChangelog = true
                continue
            }
            if recordingChangelog {
                if line.contains("一键在线更新") || line.contains("发布时间") || line.contains("安装说明") || line.hasPrefix("http://") || line.hasPrefix("https://") {
                    break
                }
                let cleanLine = line.replacingOccurrences(of: #"^[•\-\*\d\.\s、]+"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanLine.isEmpty {
                    logs.append(cleanLine)
                }
            }
        }
        
        // 若未找到【更新日志】关键词标记，则提取所有以 • / - / * 开头的行
        if logs.isEmpty {
            for line in lines {
                if line.hasPrefix("•") || line.hasPrefix("-") || line.hasPrefix("*") {
                    let cleanLine = line.replacingOccurrences(of: #"^[•\-\*\d\.\s、]+"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanLine.isEmpty {
                        logs.append(cleanLine)
                    }
                }
            }
        }
        
        if logs.isEmpty {
            logs = ["包含稳定性提升与功能改进。"]
        }
        return (title, logs)
    }
    
    
    private func compareVersion(_ v1: String, isNewerThan v2: String) -> Bool {
        let clean1 = v1.trimmingCharacters(in: CharacterSet(charactersIn: "vV ")).components(separatedBy: "-").first ?? v1
        let clean2 = v2.trimmingCharacters(in: CharacterSet(charactersIn: "vV ")).components(separatedBy: "-").first ?? v2
        
        let p1 = clean1.split(separator: ".").compactMap { Int($0) }
        let p2 = clean2.split(separator: ".").compactMap { Int($0) }
        
        let maxCount = max(p1.count, p2.count)
        for i in 0..<maxCount {
            let num1 = i < p1.count ? p1[i] : 0
            let num2 = i < p2.count ? p2[i] : 0
            if num1 > num2 { return true }
            if num1 < num2 { return false }
        }
        return false
    }
    
    private func formatDate(_ isoString: String?) -> String {
        guard let iso = isoString else { return "" }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: iso) {
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd"
            return df.string(from: date)
        }
        return String(iso.prefix(10))
    }
    
    private func showNoticeAlert(title: String, message: String) {
        guard let windowScene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
        
        var topVC = rootVC
        while let presented = topVC.presentedViewController {
            topVC = presented
        }
        
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "知道了", style: .default, handler: nil))
        topVC.present(alert, animated: true)
    }
}

// MARK: - 跨线路断点续传下载代理 (HTTP Range + 本地 .part 持久化)

private final class ResumableDownloadDelegate: NSObject, URLSessionDataDelegate {
    private let partFileURL: URL
    private var baseBytes: Int64
    private var totalExpectedBytes: Int64 = 0
    private var sessionBytesReceived: Int64 = 0
    private var fileHandle: FileHandle?
    private var lastStatusCode: Int?
    private var handledTerminalResponse = false
    
    private let onProgress: (Double, Int64, Int64, Int64) -> Void
    private let onComplete: (URL?, Int?, Error?) -> Void
    
    init(
        partFileURL: URL,
        existingBytes: Int64,
        onProgress: @escaping (Double, Int64, Int64, Int64) -> Void,
        onComplete: @escaping (URL?, Int?, Error?) -> Void
    ) {
        self.partFileURL = partFileURL
        self.baseBytes = existingBytes
        self.onProgress = onProgress
        self.onComplete = onComplete
        super.init()
    }
    
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let httpResp = response as? HTTPURLResponse
        let statusCode = httpResp?.statusCode ?? 200
        self.lastStatusCode = statusCode
        
        if statusCode == 416 {
            // 若 Content-Range 表明本地已完整下载，直接转正完成；否则通知上层重置
            if let contentRange = httpResp?.value(forHTTPHeaderField: "Content-Range"),
               let totalStr = contentRange.split(separator: "/").last,
               let total = Int64(totalStr),
               total >= 1024 * 1024,
               baseBytes == total,
               let finalURL = finalizePartFile() {
                handledTerminalResponse = true
                completionHandler(.cancel)
                onComplete(finalURL, 200, nil)
                return
            }
            handledTerminalResponse = true
            completionHandler(.cancel)
            onComplete(nil, 416, nil)
            return
        }
        
        guard (200..<300).contains(statusCode) else {
            handledTerminalResponse = true
            completionHandler(.cancel)
            onComplete(nil, statusCode, nil)
            return
        }
        
        let fm = FileManager.default
        try? fm.createDirectory(at: partFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        
        if statusCode == 206 && baseBytes > 0 {
            // 服务器支持 Range 断点续传，从文件末尾继续追加
            if let contentRange = httpResp?.value(forHTTPHeaderField: "Content-Range"),
               let totalStr = contentRange.split(separator: "/").last,
               let parsedTotal = Int64(totalStr), parsedTotal > 0 {
                totalExpectedBytes = parsedTotal
            } else if response.expectedContentLength > 0 {
                totalExpectedBytes = baseBytes + response.expectedContentLength
            }
            if !fm.fileExists(atPath: partFileURL.path) {
                fm.createFile(atPath: partFileURL.path, contents: nil)
                baseBytes = 0
            }
            fileHandle = try? FileHandle(forWritingTo: partFileURL)
            fileHandle?.seekToEndOfFile()
        } else {
            // HTTP 200：服务器不支持 Range 或首次下载，从 0 覆盖写入
            baseBytes = 0
            totalExpectedBytes = response.expectedContentLength > 0 ? response.expectedContentLength : 0
            fm.createFile(atPath: partFileURL.path, contents: nil)
            fileHandle = try? FileHandle(forWritingTo: partFileURL)
        }
        
        completionHandler(.allow)
    }
    
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !handledTerminalResponse else { return }
        if fileHandle == nil {
            FileManager.default.createFile(atPath: partFileURL.path, contents: nil)
            fileHandle = try? FileHandle(forWritingTo: partFileURL)
            fileHandle?.seekToEndOfFile()
        }
        do {
            try fileHandle?.write(contentsOf: data)
        } catch {
            NSLog("[AppUpdateService] 写入断点缓存失败: %@", error.localizedDescription)
        }
        sessionBytesReceived += Int64(data.count)
        let totalOnDisk = baseBytes + sessionBytesReceived
        let progress = totalExpectedBytes > 0 ? min(1.0, Double(totalOnDisk) / Double(totalExpectedBytes)) : 0.0
        onProgress(progress, totalOnDisk, totalExpectedBytes, sessionBytesReceived)
    }
    
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? fileHandle?.close()
        fileHandle = nil
        
        if handledTerminalResponse {
            return
        }
        
        if let error = error {
            onComplete(nil, lastStatusCode, error)
            return
        }
        
        if let finalURL = finalizePartFile() {
            onComplete(finalURL, lastStatusCode, nil)
        } else {
            onComplete(nil, lastStatusCode, NSError(domain: "DownloadError", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法保存下载的更新包"]))
        }
    }
    
    private func finalizePartFile() -> URL? {
        let fm = FileManager.default
        let targetName = partFileURL.deletingPathExtension().lastPathComponent // 去掉 .part，保留 .ipa
        let finalURL = partFileURL.deletingLastPathComponent().appendingPathComponent(targetName)
        try? fm.removeItem(at: finalURL)
        do {
            try fm.moveItem(at: partFileURL, to: finalURL)
            return finalURL
        } catch {
            do {
                try fm.copyItem(at: partFileURL, to: finalURL)
                try? fm.removeItem(at: partFileURL)
                return finalURL
            } catch {
                return nil
            }
        }
    }
}

private extension AppUpdateService {
    static func firstRegexCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let swiftRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    static func allRegexCaptures(pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, options: [], range: range).compactMap { match in
            guard match.numberOfRanges > 1,
                  let swiftRange = Range(match.range(at: 1), in: text) else {
                return nil
            }
            return String(text[swiftRange])
        }
    }

    static func decodeBasicHTMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }
}
