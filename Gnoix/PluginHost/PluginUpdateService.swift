//
//  PluginUpdateService.swift
//  PluginHost
//
//  纯宿主插件自更新服务：
//  - 宿主本身不硬编码任何插件 URL 或闭源插件列表；
//  - 仅读取已安装插件自身 manifest.json 声明的 `updateURL`（强制 HTTPS）；
//  - 自动兼容 3 种托管格式：
//      1. 聚合索引 JSON（如 `{ "plugins": [ { "id", "version", "apiVersion", "downloadURL", "sha256", "size", "changelog" } ] }`）
//      2. 单插件元数据 JSON（`{ "id", "version", "apiVersion", "downloadURL", "sha256", "size", "changelog" }`）
//      3. GitHub Releases API（`https://api.github.com/repos/<owner>/<repo>/releases/latest`，自动匹配 `.gnoixplugin` 资产）
//  - 具备 SemVer 对比、apiVersion 契约闸门、SHA-256 完整性校验、流式下载进度与原子覆盖安装。
//

import Foundation
import Combine
import CryptoKit
import GnoixPluginKit

public struct PluginUpdateCandidate: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let currentVersion: String
    public let latestVersion: String
    public let apiVersion: Int
    public let downloadURL: URL
    public let sha256: String?
    public let fileSize: Int64?
    public let changelog: String?

    public var isAPICompatible: Bool {
        apiVersion == ModulePluginLoader.apiVersion
    }
}

public enum PluginUpdateInstallState: Equatable {
    case idle
    case downloading(progress: Double)
    case verifying
    case installing
    case completed(version: String)
    case failed(message: String)
}

public enum PluginUpdateError: LocalizedError {
    case insecureURL(String)
    case invalidMetadata(String)
    case incompatibleAPI(pluginAPI: Int, hostAPI: Int)
    case checksumMismatch(expected: String, actual: String)
    case downloadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .insecureURL(let raw):
            return "出于安全限制，插件更新地址必须使用 HTTPS：\(raw)"
        case .invalidMetadata(let msg):
            return "无法解析插件更新元数据：\(msg)"
        case .incompatibleAPI(let pluginAPI, let hostAPI):
            return "新版插件契约版本不兼容（插件 API v\(pluginAPI)，当前宿主 API v\(hostAPI)），请先升级 Gnoix 宿主。"
        case .checksumMismatch:
            return "插件包完整性校验 (SHA-256) 未通过，已中止更新以保护现有插件。"
        case .downloadFailed(let msg):
            return "下载插件更新失败：\(msg)"
        }
    }
}

@MainActor
public final class PluginUpdateService: ObservableObject {
    public static let shared = PluginUpdateService()

    /// 按插件 id 索引的可用更新
    @Published public private(set) var availableUpdates: [String: PluginUpdateCandidate] = [:]
    /// 按插件 id 索引的安装进度状态
    @Published public private(set) var installStates: [String: PluginUpdateInstallState] = [:]
    /// 是否正在检查更新
    @Published public private(set) var isChecking: Bool = false
    /// 最近一次检查时间
    @Published public private(set) var lastCheckedAt: Date?
    /// 最近一次检查错误摘要（仅全部失败时展示）
    @Published public private(set) var lastCheckError: String?

    private let checkCooldown: TimeInterval = 600 // 10 分钟静默冷却

    private init() {}

    public var availableUpdateCount: Int {
        availableUpdates.values.filter { $0.isAPICompatible }.count
    }

    public func updateCandidate(for pluginID: String) -> PluginUpdateCandidate? {
        availableUpdates[pluginID]
    }

    public func installState(for pluginID: String) -> PluginUpdateInstallState {
        installStates[pluginID] ?? .idle
    }

    // MARK: - 检查更新

    /// 检查全部已安装且声明了 `updateURL` 的插件
    public func checkAllInstalledPlugins(force: Bool = false) async {
        if isChecking { return }
        if !force, let last = lastCheckedAt, Date().timeIntervalSince(last) < checkCooldown {
            return
        }

        let loader = ModulePluginLoader.shared
        loader.refreshDiscoveredRecords()
        let updatable = loader.records.filter { record in
            guard let raw = record.updateURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return false
            }
            return true
        }

        guard !updatable.isEmpty else {
            availableUpdates = [:]
            lastCheckedAt = Date()
            lastCheckError = nil
            return
        }

        isChecking = true
        lastCheckError = nil
        defer {
            isChecking = false
            lastCheckedAt = Date()
        }

        // 按 updateURL 合并去重请求：多个插件共用同一 index.json 时只请求一次
        var groupedByURL: [String: [GnoixPluginRecord]] = [:]
        for record in updatable {
            guard let raw = record.updateURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
            groupedByURL[raw, default: []].append(record)
        }

        var foundUpdates: [String: PluginUpdateCandidate] = [:]
        var errors: [String] = []

        await withTaskGroup(of: (String, Result<Data, Error>).self) { group in
            for urlString in groupedByURL.keys {
                group.addTask {
                    do {
                        let data = try await Self.fetchMetadataData(urlString: urlString)
                        return (urlString, .success(data))
                    } catch {
                        return (urlString, .failure(error))
                    }
                }
            }

            for await (urlString, result) in group {
                guard let records = groupedByURL[urlString] else { continue }
                switch result {
                case .success(let data):
                    for record in records {
                        if let candidate = Self.parseCandidate(from: data, for: record),
                           Self.isVersionNewer(candidate.latestVersion, than: record.version) {
                            foundUpdates[record.id] = candidate
                        }
                    }
                case .failure(let error):
                    errors.append(error.localizedDescription)
                }
            }
        }

        availableUpdates = foundUpdates
        if foundUpdates.isEmpty && !errors.isEmpty {
            lastCheckError = errors.first
        }
    }

    // MARK: - 下载并安装单个 / 全部更新

    /// 通用插件包下载、SHA-256 校验与安装管线（供自更新与插件商店共同复用）
    @discardableResult
    public func downloadAndInstallPackage(
        pluginID: String,
        downloadURL: URL,
        expectedSHA256: String?,
        expectedBytes: Int64?,
        apiVersion: Int
    ) async throws -> GnoixPluginManifest {
        guard apiVersion == ModulePluginLoader.apiVersion else {
            let err = PluginUpdateError.incompatibleAPI(pluginAPI: apiVersion, hostAPI: ModulePluginLoader.apiVersion)
            installStates[pluginID] = .failed(message: err.localizedDescription)
            throw err
        }
        guard downloadURL.scheme?.lowercased() == "https" else {
            let err = PluginUpdateError.insecureURL(downloadURL.absoluteString)
            installStates[pluginID] = .failed(message: err.localizedDescription)
            throw err
        }

        // SHA-256 必填且必须为 64 位十六进制，缺失或格式非法一律拒绝安装
        guard let normalizedHash = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalizedHash.isEmpty else {
            let err = PluginUpdateError.invalidMetadata("插件索引缺少 SHA-256 校验值（index 中 sha256 为必填项），已拒绝安装")
            installStates[pluginID] = .failed(message: err.localizedDescription)
            throw err
        }
        let hexSet = CharacterSet(charactersIn: "0123456789abcdef")
        guard normalizedHash.count == 64, normalizedHash.unicodeScalars.allSatisfy({ hexSet.contains($0) }) else {
            let err = PluginUpdateError.invalidMetadata("插件索引 SHA-256 校验值格式非法，已拒绝安装")
            installStates[pluginID] = .failed(message: err.localizedDescription)
            throw err
        }

        installStates[pluginID] = .downloading(progress: 0.0)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnoix_plugin_update_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let filename = downloadURL.lastPathComponent.isEmpty
            ? "\(pluginID).gnoixplugin"
            : downloadURL.lastPathComponent
        let destFile = tempDir.appendingPathComponent(filename)

        do {
            // 插件包若来自 GitHub（Releases / raw / githubusercontent），优先走当前加速节点，
            // 失败自动切换其它节点，最后回退官方直连；每条线路下载后都执行 SHA-256 校验。
            let candidates = Self.downloadCandidateURLs(for: downloadURL)
            var lastDownloadError: Error?
            var verified = false
            for (index, candidate) in candidates.enumerated() {
                try Task.checkCancellation()
                if index > 0 || FileManager.default.fileExists(atPath: destFile.path) {
                    try? FileManager.default.removeItem(at: destFile)
                }
                installStates[pluginID] = .downloading(progress: 0.0)
                do {
                    try await downloadFile(
                        from: candidate,
                        to: destFile,
                        expectedBytes: expectedBytes
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, case .downloading = self.installStates[pluginID] else { return }
                            self.installStates[pluginID] = .downloading(progress: progress)
                        }
                    }

                    installStates[pluginID] = .verifying
                    let actualHash = try await Task.detached(priority: .userInitiated) {
                        try Self.sha256Hex(of: destFile)
                    }.value
                    guard actualHash == normalizedHash else {
                        let mismatch = PluginUpdateError.checksumMismatch(expected: normalizedHash, actual: actualHash)
                        lastDownloadError = mismatch
                        NSLog("[PluginUpdate] ⚠️ 插件下载线路校验不一致，切换下一线路 (%d/%d): %@",
                              index + 1, candidates.count, candidate.absoluteString)
                        try? FileManager.default.removeItem(at: destFile)
                        continue
                    }
                    verified = true
                    break
                } catch {
                    if Task.isCancelled || error is CancellationError { throw error }
                    lastDownloadError = error
                    try? FileManager.default.removeItem(at: destFile)
                    NSLog("[PluginUpdate] ⚠️ 插件下载线路失败 (%d/%d) %@: %@",
                          index + 1, candidates.count, candidate.absoluteString, error.localizedDescription)
                }
            }
            guard verified else {
                throw lastDownloadError ?? PluginUpdateError.downloadFailed("所有下载线路均失败")
            }

            installStates[pluginID] = .installing
            // 安装前/后均校验 manifest.id 与索引 id 一致
            let installedManifest = try await ModulePluginLoader.shared.installPluginAsync(from: destFile, expectedID: pluginID)
            guard installedManifest.id.caseInsensitiveCompare(pluginID) == .orderedSame else {
                throw PluginUpdateError.invalidMetadata("已下载插件 manifest.id（\(installedManifest.id)）与索引 id（\(pluginID)）不一致，已拒绝安装")
            }
            availableUpdates.removeValue(forKey: pluginID)
            if let matchedKey = availableUpdates.keys.first(where: { $0.caseInsensitiveCompare(pluginID) == .orderedSame }) {
                availableUpdates.removeValue(forKey: matchedKey)
            }
            installStates[pluginID] = .completed(version: installedManifest.version)
            return installedManifest
        } catch {
            installStates[pluginID] = .failed(message: error.localizedDescription)
            throw error
        }
    }

    @discardableResult
    public func installUpdate(for pluginID: String) async throws -> GnoixPluginManifest {
        guard let candidate = availableUpdates[pluginID] else {
            throw PluginUpdateError.invalidMetadata("未找到该插件的可用更新信息")
        }
        return try await downloadAndInstallPackage(
            pluginID: pluginID,
            downloadURL: candidate.downloadURL,
            expectedSHA256: candidate.sha256,
            expectedBytes: candidate.fileSize,
            apiVersion: candidate.apiVersion
        )
    }

    public func installAllAvailableUpdates() async -> (succeeded: Int, failed: Int) {
        let targets = availableUpdates.values
            .filter { $0.isAPICompatible }
            .sorted { $0.id < $1.id }
        var succeeded = 0
        var failed = 0
        for candidate in targets {
            do {
                _ = try await installUpdate(for: candidate.id)
                succeeded += 1
            } catch {
                failed += 1
            }
        }
        return (succeeded, failed)
    }

    // MARK: - 网络请求与元数据解析

    /// GitHub 插件包下载候选线路：当前加速节点 → 其它已配置节点 → 原始链接兜底。
    nonisolated static func downloadCandidateURLs(for url: URL) -> [URL] {
        var list = GitHubAccelerationHelper.isGitHubURL(url.absoluteString)
            ? GitHubAccelerationHelper.candidateURLs(for: url)
            : [url]
        // 若索引里写的是某个已加速地址，cleanOriginalURLString 可能将其还原；
        // 保留原始 URL 作为最后兜底，避免未知代理前缀导致所有线路失效。
        if !list.contains(where: { $0.absoluteString == url.absoluteString }) {
            list.append(url)
        }
        return list
    }

    nonisolated private static func metadataCandidateURLs(for url: URL) -> [URL] {
        guard GitHubAccelerationHelper.isGitHubURL(url.absoluteString) else { return [url] }
        if url.host?.lowercased() == "api.github.com" {
            // GitHub API 多数公共镜像不支持，先直连；失败再尝试当前加速节点
            let accelerated = GitHubAccelerationHelper.acceleratedURL(for: url)
            var list = [url]
            if accelerated.absoluteString != url.absoluteString {
                list.append(accelerated)
            }
            return list
        }
        return downloadCandidateURLs(for: url)
    }

    nonisolated static func fetchMetadataData(urlString: String) async throws -> Data {
        guard let url = URL(string: urlString), url.scheme?.lowercased() == "https" else {
            throw PluginUpdateError.insecureURL(urlString)
        }
        let candidates = metadataCandidateURLs(for: url)
        var lastError: Error?
        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            do {
                var request = URLRequest(url: candidate, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
                request.setValue("GnoixPluginUpdater/1.0", forHTTPHeaderField: "User-Agent")
                if url.host?.lowercased() == "api.github.com" {
                    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                }
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw PluginUpdateError.invalidMetadata("HTTP \(http.statusCode)")
                }
                // 加速节点失败时可能返回 200 HTML 错误页，校验为 JSON 再接受，避免误判「暂无更新」
                let trimmed = data.drop(while: { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 })
                guard let first = trimmed.first, first == 0x7B || first == 0x5B else {
                    throw PluginUpdateError.invalidMetadata("响应不是有效 JSON")
                }
                return data
            } catch {
                if Task.isCancelled || error is CancellationError { throw error }
                lastError = error
                NSLog("[PluginUpdate] ⚠️ 插件元数据线路失败 (%d/%d) %@: %@",
                      index + 1, candidates.count, candidate.absoluteString, error.localizedDescription)
            }
        }
        throw lastError ?? PluginUpdateError.invalidMetadata("无法获取插件元数据")
    }

    /// 兼容三种响应结构：聚合索引 JSON、单插件 JSON、GitHub Releases API
    nonisolated private static func parseCandidate(from data: Data, for record: GnoixPluginRecord) -> PluginUpdateCandidate? {
        guard let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return nil
        }

        // 1. 聚合索引格式：{ "plugins": [ { "id": ..., "version": ..., "downloadURL": ... } ] }
        if let list = obj["plugins"] as? [[String: Any]] {
            if let entry = list.first(where: { ($0["id"] as? String)?.lowercased() == record.id.lowercased() }) {
                return buildCandidate(fromEntry: entry, record: record)
            }
            return nil
        }

        // 2. GitHub Releases API：{ "tag_name": "v1.0.2", "assets": [ { "name": "...gnoixplugin", "browser_download_url": "..." } ] }
        if let tagName = obj["tag_name"] as? String, let assets = obj["assets"] as? [[String: Any]] {
            let matchedAsset = assets.first(where: { asset in
                let name = (asset["name"] as? String)?.lowercased() ?? ""
                return name.hasSuffix(".gnoixplugin") || name.hasSuffix(".zip")
            })
            guard let dlStr = matchedAsset?["browser_download_url"] as? String,
                  let dlURL = URL(string: dlStr),
                  dlURL.scheme?.lowercased() == "https" else {
                return nil
            }
            let normalizedVersion = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"^[vV]"#, with: "", options: .regularExpression)
            let size = (matchedAsset?["size"] as? NSNumber)?.int64Value
            let body = (obj["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            var digestSHA: String? = nil
            if let digest = matchedAsset?["digest"] as? String, digest.lowercased().hasPrefix("sha256:") {
                digestSHA = String(digest.dropFirst("sha256:".count))
            }
            return PluginUpdateCandidate(
                id: record.id,
                name: record.name,
                currentVersion: record.version,
                latestVersion: normalizedVersion,
                apiVersion: record.apiVersion,
                downloadURL: dlURL,
                sha256: digestSHA,
                fileSize: size,
                changelog: body?.isEmpty == true ? nil : body
            )
        }

        // 3. 单插件元数据格式：{ "id": ..., "version": ..., "downloadURL": ... }
        if let entryID = obj["id"] as? String, entryID.lowercased() != record.id.lowercased() {
            return nil
        }
        return buildCandidate(fromEntry: obj, record: record)
    }

    nonisolated private static func buildCandidate(fromEntry entry: [String: Any], record: GnoixPluginRecord) -> PluginUpdateCandidate? {
        guard let rawVersion = (entry["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawVersion.isEmpty else {
            return nil
        }
        let dlStr = (entry["downloadURL"] as? String)
            ?? (entry["downloadUrl"] as? String)
            ?? (entry["url"] as? String)
        guard let dlStr, let dlURL = URL(string: dlStr), dlURL.scheme?.lowercased() == "https" else {
            return nil
        }
        let apiVer = (entry["apiVersion"] as? Int) ?? record.apiVersion
        // 第 4 批 hotd0g：index 中 SHA256 改为必填（64 位十六进制），缺失拒绝进入可安装更新。
        guard let rawSha = entry["sha256"] as? String else {
            NSLog("[PluginUpdate] ⚠️ 索引条目 %@ 缺少 sha256，已拒绝更新", record.id)
            return nil
        }
        let sha = rawSha.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hexSet = CharacterSet(charactersIn: "0123456789abcdef")
        guard sha.count == 64, sha.unicodeScalars.allSatisfy({ hexSet.contains($0) }) else {
            NSLog("[PluginUpdate] ⚠️ 索引条目 %@ 的 sha256 非法，已拒绝更新", record.id)
            return nil
        }
        let size = (entry["size"] as? NSNumber)?.int64Value ?? (entry["fileSize"] as? NSNumber)?.int64Value
        let changelog: String?
        if let lines = entry["changelog"] as? [String] {
            changelog = lines.joined(separator: "\n")
        } else {
            changelog = entry["changelog"] as? String
        }
        let cleanVersion = rawVersion.replacingOccurrences(of: #"^[vV]"#, with: "", options: .regularExpression)
        return PluginUpdateCandidate(
            id: record.id,
            name: (entry["name"] as? String) ?? record.name,
            currentVersion: record.version,
            latestVersion: cleanVersion,
            apiVersion: apiVer,
            downloadURL: dlURL,
            sha256: sha,
            fileSize: size,
            changelog: changelog?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// SemVer 语义版本比较（支持 1.0.2 vs 1.0.10、自动忽略前导 v）
    nonisolated public static func isVersionNewer(_ remote: String, than local: String) -> Bool {
        func extractParts(_ v: String) -> (nums: [Int], preRank: Int, preNums: [Int])? {
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let pattern = #"(?i)(?:^|[^a-z0-9])v?(\d+(?:\.\d+)+)(?:[-.](alpha|beta|rc|pre|dev)([a-z0-9.]*))?"#
            var core: String?
            var preLabel: String?
            var preSuffix: String?
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
               let coreRange = Range(match.range(at: 1), in: trimmed) {
                core = String(trimmed[coreRange])
                if let pRange = Range(match.range(at: 2), in: trimmed) {
                    preLabel = String(trimmed[pRange]).lowercased()
                }
                if let sRange = Range(match.range(at: 3), in: trimmed) {
                    preSuffix = String(trimmed[sRange])
                }
            } else {
                let fallbackPattern = #"(?i)^v?(\d{1,5})(?:[-.](alpha|beta|rc|pre|dev)([a-z0-9.]*))?$"#
                if let regex = try? NSRegularExpression(pattern: fallbackPattern),
                   let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
                   let coreRange = Range(match.range(at: 1), in: trimmed) {
                    core = String(trimmed[coreRange])
                    if let pRange = Range(match.range(at: 2), in: trimmed) {
                        preLabel = String(trimmed[pRange]).lowercased()
                    }
                    if let sRange = Range(match.range(at: 3), in: trimmed) {
                        preSuffix = String(trimmed[sRange])
                    }
                }
            }
            guard let core else { return nil }
            let nums = core.split(separator: ".").map { Int($0) ?? 0 }
            guard !nums.isEmpty else { return nil }
            let preRank: Int
            switch preLabel {
            case nil: preRank = 4
            case "rc", "pre": preRank = 3
            case "beta": preRank = 2
            case "alpha": preRank = 1
            case "dev": preRank = 0
            default: preRank = 4
            }
            let preNums: [Int] = (preSuffix ?? "").split { !$0.isNumber }.compactMap { Int($0) }
            return (nums, preRank, preNums)
        }
        guard let r = extractParts(remote), let l = extractParts(local) else { return false }
        let count = max(r.nums.count, l.nums.count)
        for idx in 0..<count {
            let rv = idx < r.nums.count ? r.nums[idx] : 0
            let lv = idx < l.nums.count ? l.nums[idx] : 0
            if rv != lv { return rv > lv }
        }
        if r.preRank != l.preRank {
            return r.preRank > l.preRank
        }
        let preCount = max(r.preNums.count, l.preNums.count)
        for idx in 0..<preCount {
            let rv = idx < r.preNums.count ? r.preNums[idx] : 0
            let lv = idx < l.preNums.count ? l.preNums[idx] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }

    nonisolated private static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func downloadFile(
        from url: URL,
        to destination: URL,
        expectedBytes: Int64?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let delegate = PluginDownloadDelegate(
            destination: destination,
            fallbackExpectedBytes: expectedBytes,
            onProgress: onProgress
        )
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        // 空闲 30 秒无数据即判定线路失效；代理节点卡死时快速切换下一节点
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("GnoixPluginUpdater/1.0", forHTTPHeaderField: "User-Agent")

        let task = session.downloadTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.attach(continuation: continuation)
                if Task.isCancelled {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }
}

private final class PluginDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let fallbackExpectedBytes: Int64?
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var didResume = false
    private var lastReportedProgress: Double = 0
    private var lastReportTimestamp: TimeInterval = 0

    init(
        destination: URL,
        fallbackExpectedBytes: Int64?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) {
        self.destination = destination
        self.fallbackExpectedBytes = fallbackExpectedBytes
        self.onProgress = onProgress
    }

    func attach(continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    private func finishOnce(with result: Result<Void, Error>) {
        lock.lock()
        guard !didResume, let cont = continuation else {
            lock.unlock()
            return
        }
        didResume = true
        continuation = nil
        lock.unlock()

        switch result {
        case .success:
            cont.resume()
        case .failure(let error):
            cont.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let expected = totalBytesExpectedToWrite > 0
            ? totalBytesExpectedToWrite
            : (fallbackExpectedBytes ?? 0)
        guard expected > 0 else { return }

        let ratio = min(0.99, max(0.0, Double(totalBytesWritten) / Double(expected)))
        let now = Date.timeIntervalSinceReferenceDate

        lock.lock()
        let delta = ratio - lastReportedProgress
        let elapsed = now - lastReportTimestamp
        guard delta >= 0.01 || elapsed >= 0.05 else {
            lock.unlock()
            return
        }
        lastReportedProgress = ratio
        lastReportTimestamp = now
        lock.unlock()

        onProgress(ratio)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finishOnce(with: .failure(PluginUpdateError.downloadFailed("HTTP \(http.statusCode)")))
            return
        }

        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: location, to: destination)
            onProgress(1.0)
            finishOnce(with: .success(()))
        } catch {
            finishOnce(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finishOnce(with: .failure(error))
        } else {
            // 若未触发 didFinishDownloadingTo 就结束，兜底返回下载失败避免永久挂起
            finishOnce(with: .failure(PluginUpdateError.downloadFailed("下载意外中断")))
        }
    }
}
