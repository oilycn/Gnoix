//
//  ModulePluginLoader.swift
//  PluginHost
//
//  通用运行时插件加载器：扫描 → 校验 → 禁用过滤 → 递归重签 → 依赖预载 → dlopen → 取入口类 → 注册。
//
//  设计约束：
//  1. iOS 非越狱环境下未签名/异签的动态库 dlopen 会 errno=1 直接 SIGKILL，
//     所以外部插件加载前必须用宿主证书递归重签（复用 ZSignBridge.signContainerMachOFiles）。
//  2. Swift 无稳定 ABI，插件必须匹配宿主契约版本；用 apiVersion 闸门拒绝不匹配的插件。
//  3. 外部插件优先于内嵌插件：支持用户单独安装/覆盖/升级任意第三方或官方插件。
//  4. 兼容任意第三方依赖：插件可自带私有 Frameworks/*.framework，加载器会自动重签并加载。
//

import Foundation
import Combine
import CryptoKit
import GnoixPluginKit
import ZIPFoundation

public struct GnoixPluginRecord: Identifiable, Equatable {
    public enum Source: String, Equatable {
        case embedded
        case installed

        public var label: String {
            switch self {
            case .embedded: return "内置"
            case .installed: return "外部安装"
            }
        }
    }

    public let id: String
    public let name: String
    public let version: String
    public let apiVersion: Int
    public let entryClass: String
    public let author: String?
    public let details: String?
    public let updateURL: String?
    public let source: Source
    public let directory: URL
    public var isEnabled: Bool
    public var outcome: GnoixPluginLoadOutcome

    public static func == (lhs: GnoixPluginRecord, rhs: GnoixPluginRecord) -> Bool {
        lhs.id == rhs.id &&
        lhs.version == rhs.version &&
        lhs.updateURL == rhs.updateURL &&
        lhs.source == rhs.source &&
        lhs.isEnabled == rhs.isEnabled &&
        lhs.outcome.description == rhs.outcome.description
    }
}

public enum GnoixPluginInstallError: LocalizedError {
    case invalidPackage(String)
    case incompatibleAPI(pluginVersion: Int, hostVersion: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidPackage(let msg):
            return "无效的插件包：\(msg)"
        case .incompatibleAPI(let pluginVersion, let hostVersion):
            return "插件契约版本不兼容（插件 API v\(pluginVersion)，当前宿主 API v\(hostVersion)）"
        }
    }
}

@MainActor
public final class ModulePluginLoader: ObservableObject {
    public static let shared = ModulePluginLoader()

    /// 契约版本：GnoixPluginKit 不兼容变更时 +1
    public static let apiVersion = 1

    private static let disabledPluginsDefaultsKey = "GnoixDisabledPluginIDs"

    /// 已发现及加载的插件记录（供插件管理 UI 展示）
    @Published public private(set) var records: [GnoixPluginRecord] = []

    /// 插件配置是否已变更、需要重启生效
    @Published public var needsRestartToApplyChanges: Bool = false

    private init() {}

    // MARK: - 目录与状态

    /// 插件根目录：Documents/Plugins
    public var pluginsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("Plugins", isDirectory: true)
    }

    /// 已加载的 handle，避免重复 dlopen / 过早被卸载
    private var loadedHandles: [String: UnsafeMutableRawPointer] = [:]
    private var loadedDependencyHandles: [String: UnsafeMutableRawPointer] = [:]

    /// 已禁用的插件 ID 集合
    public var disabledPluginIDs: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: Self.disabledPluginsDefaultsKey) ?? [])
    }

    public func isPluginEnabled(id: String) -> Bool {
        !disabledPluginIDs.contains(id)
    }

    public func setPluginEnabled(_ enabled: Bool, id: String) {
        var set = disabledPluginIDs
        if enabled {
            set.remove(id)
        } else {
            set.insert(id)
        }
        UserDefaults.standard.set(Array(set).sorted(), forKey: Self.disabledPluginsDefaultsKey)
        if let idx = records.firstIndex(where: { $0.id == id }) {
            records[idx].isEnabled = enabled
        }
        needsRestartToApplyChanges = true
    }

    public var loadedCount: Int {
        records.filter { $0.outcome.isLoaded }.count
    }

    /// 已加载且未在本次会话被关闭的插件数。
    /// 用户关闭插件后进程内模块仍在内存中，但开关已生效为“重启后卸载”，
    /// 因此计数必须把 isEnabled 算进去，否则界面会出现“已关闭却仍计入已加载”的矛盾。
    public var enabledLoadedCount: Int {
        records.filter { $0.isEnabled && $0.outcome.isLoaded }.count
    }

    // MARK: - 扫描

    /// 扫描所有插件来源：先用户安装目录（允许覆盖），再 App 内嵌框架。
    public func discover() -> [(manifest: GnoixPluginManifest, directory: URL, source: GnoixPluginRecord.Source)] {
        var found: [(GnoixPluginManifest, URL, GnoixPluginRecord.Source)] = []
        var seen = Set<String>()

        // 1. 用户安装：Documents/Plugins/*（优先，便于独立安装或热替换更新）
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(
            at: pluginsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue else { continue }
                guard let manifest = readManifest(in: entry), !seen.contains(manifest.id) else { continue }
                seen.insert(manifest.id)
                found.append((manifest, entry, .installed))
            }
        }

        // 2. App 内嵌：Gnoix.app/Frameworks/*.framework（Info.plist 带 GnoixPlugin* 键）
        for dir in embeddedPluginDirectories() {
            if let manifest = readEmbeddedManifest(in: dir), !seen.contains(manifest.id) {
                seen.insert(manifest.id)
                found.append((manifest, dir, .embedded))
            }
        }

        return found
    }

    /// 仅刷新记录列表（不执行 dlopen），用于导入或删除插件后更新 UI
    public func refreshDiscoveredRecords() {
        let existingByID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        let discovered = discover()
        var updated: [GnoixPluginRecord] = []

        for item in discovered.sorted(by: { $0.manifest.id < $1.manifest.id }) {
            let m = item.manifest
            let enabled = isPluginEnabled(id: m.id)
            let outcome: GnoixPluginLoadOutcome
            if let existing = existingByID[m.id], existing.directory == item.directory {
                outcome = existing.outcome
            } else {
                outcome = enabled ? .skipped("待重启加载") : .skipped("已禁用")
            }
            updated.append(GnoixPluginRecord(
                id: m.id,
                name: m.name,
                version: m.version,
                apiVersion: m.apiVersion,
                entryClass: m.entryClass,
                author: m.author,
                details: m.details,
                updateURL: m.updateURL,
                source: item.source,
                directory: item.directory,
                isEnabled: enabled,
                outcome: outcome
            ))
        }
        records = updated
    }

    /// App 包内 Frameworks 目录下所有 .framework
    private func embeddedPluginDirectories() -> [URL] {
        let fm = FileManager.default
        let frameworksURL = Bundle.main.bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: frameworksURL, includingPropertiesForKeys: nil) else {
            return []
        }
        return items.filter { $0.pathExtension == "framework" }
    }

    /// 从 framework 的 Info.plist 读取插件元数据
    private func readEmbeddedManifest(in frameworkURL: URL) -> GnoixPluginManifest? {
        let plistURL = frameworkURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = plist["GnoixPluginID"] as? String,
              let entry = plist["GnoixPluginEntryClass"] as? String else {
            return nil
        }
        return GnoixPluginManifest(
            id: id,
            name: (plist["GnoixPluginName"] as? String) ?? id,
            version: (plist["CFBundleShortVersionString"] as? String) ?? "1.0.0",
            apiVersion: (plist["GnoixPluginAPIVersion"] as? Int) ?? 0,
            entryClass: entry,
            binaryPath: nil,
            author: plist["GnoixPluginAuthor"] as? String,
            details: plist["GnoixPluginDescription"] as? String,
            updateURL: plist["GnoixPluginUpdateURL"] as? String
        )
    }

    /// 从任意插件目录读取清单：优先 manifest.json，其次目录本身或子目录中 .framework 的 Info.plist
    private func readManifest(in directory: URL) -> GnoixPluginManifest? {
        let candidates = ["manifest.json", "plugin.json", "Info.json"]
        for name in candidates {
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url) else { continue }
            if let m = try? JSONDecoder().decode(GnoixPluginManifest.self, from: data) {
                return m
            }
        }
        if directory.pathExtension == "framework", let m = readEmbeddedManifest(in: directory) {
            return m
        }
        if let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "framework" {
                if let m = readEmbeddedManifest(in: item) {
                    return m
                }
            }
        }
        return nil
    }

    // MARK: - 加载

    /// 加载所有可发现的插件，返回每个插件的结果
    @discardableResult
    public func loadAll() -> [GnoixPluginLoadOutcome] {
        let discovered = discover()
        guard !discovered.isEmpty else {
            records = []
            log("未发现任何插件（目录：\(pluginsDirectory.path)）", level: .info)
            return []
        }

        var outcomes: [GnoixPluginLoadOutcome] = []
        var newRecords: [GnoixPluginRecord] = []

        for item in discovered.sorted(by: { $0.manifest.id < $1.manifest.id }) {
            let enabled = isPluginEnabled(id: item.manifest.id)
            let outcome: GnoixPluginLoadOutcome
            if !enabled {
                outcome = .skipped("已禁用")
            } else {
                outcome = load(manifest: item.manifest, directory: item.directory)
            }
            outcomes.append(outcome)
            newRecords.append(GnoixPluginRecord(
                id: item.manifest.id,
                name: item.manifest.name,
                version: item.manifest.version,
                apiVersion: item.manifest.apiVersion,
                entryClass: item.manifest.entryClass,
                author: item.manifest.author,
                details: item.manifest.details,
                updateURL: item.manifest.updateURL,
                source: item.source,
                directory: item.directory,
                isEnabled: enabled,
                outcome: outcome
            ))
            log("[\(item.manifest.id)] \(outcome.description)",
                level: outcome.isLoaded ? .info : .warn)
        }

        records = newRecords
        return outcomes
    }

    /// 加载单个插件
    public func load(manifest: GnoixPluginManifest, directory: URL) -> GnoixPluginLoadOutcome {
        // 1. 契约版本闸门
        guard manifest.apiVersion == Self.apiVersion else {
            return .skipped("契约版本不匹配（插件 v\(manifest.apiVersion)，宿主 v\(Self.apiVersion)）")
        }

        // 2. 幂等：同一 id 只加载一次
        guard loadedHandles[manifest.id] == nil else {
            return .skipped("已加载过")
        }

        // 3. 定位动态库
        guard let binaryURL = locateBinary(manifest: manifest, directory: directory) else {
            let listing = (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?
                .sorted().joined(separator: ", ") ?? "<无法读取>"
            return .failed("找不到动态库文件（目录 \(directory.lastPathComponent) 内容：\(listing)）")
        }
        log("[\(manifest.id)] 动态库路径：\(binaryURL.path)", level: .info)

        // 4. 重签（仅外部插件需要；带签名指纹缓存，避免每次冷启动重复重签拖慢启动）
        let isEmbedded = directory.standardizedFileURL.path.hasPrefix(Bundle.main.bundleURL.standardizedFileURL.path)
        var skippedResignByCache = false
        if !isEmbedded {
            if isSignatureCacheValid(directory: directory, manifest: manifest, binaryURL: binaryURL) {
                skippedResignByCache = true
                log("[\(manifest.id)] 命中签名缓存，跳过重复重签", level: .info)
            } else if !resignIfPossible(directory: directory, manifest: manifest, binaryURL: binaryURL) {
                // 安全默认：重签未执行/失败时拒绝加载，不再带未验证签名直接 dlopen。
                // 未签名/异签二进制在非越狱环境 dlopen 本就会被 AMFI 拦截，
                // 而同证书已签名的插件必然能命中上方的内容指纹缓存，不走此分支。
                log("[\(manifest.id)] 重签未执行/失败，已拒绝加载（未验证签名不予 dlopen）", level: .error)
                return .failed("重签失败，已拒绝加载：未验证签名的插件不会被加载，请确认签名证书可用后重试")
            }
        }

        // 5. 预加载插件自带的私有依赖库（支持 <pluginDir>/Frameworks/ 与 <Plugin>.framework/Frameworks/）
        preloadBundledDependencies(for: manifest.id, directory: directory, binaryURL: binaryURL)

        // 6. dlopen（若因跳过重签导致失败，兜底强制重签并重试一次）
        var handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_GLOBAL)
        if handle == nil, skippedResignByCache {
            log("[\(manifest.id)] 命中缓存后 dlopen 失败，兜底强制重签并重试...", level: .warn)
            if resignIfPossible(directory: directory, manifest: manifest, binaryURL: binaryURL) {
                preloadBundledDependencies(for: manifest.id, directory: directory, binaryURL: binaryURL)
                handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_GLOBAL)
            }
        }
        guard let handle else {
            let detail = String(cString: dlerror())
            log("[\(manifest.id)] dlopen 原始错误：\(detail)", level: .error)
            return .failed("dlopen 失败：\(detail)")
        }
        log("[\(manifest.id)] dlopen 成功：\(binaryURL.lastPathComponent)", level: .info)

        // 7. 解析入口类
        guard let cls = NSClassFromString(manifest.entryClass) else {
            dlclose(handle)
            return .failed("未找到入口类 \(manifest.entryClass)")
        }
        guard let entry = cls as? GnoixPluginEntryPoint.Type else {
            dlclose(handle)
            return .failed("入口类 \(manifest.entryClass) 未实现 GnoixPluginEntryPoint")
        }

        // 8. 注册
        entry.register()
        loadedHandles[manifest.id] = handle

        // 9. 校验确实注册进了注册表
        if ModuleRegistry.shared.sortedModules.contains(where: { $0.id == manifest.id }) {
            return .loaded(moduleID: manifest.id, name: manifest.name)
        }
        return .failed("入口类执行了但模块 \(manifest.id) 未出现在注册表")
    }

    // MARK: - 辅助

    /// 预加载插件附带的私有第三方动态框架（如 SnapKit / SwiftSoup 等），确保纯净宿主无需内置任何插件依赖
    private func preloadBundledDependencies(for pluginID: String, directory: URL, binaryURL: URL) {
        let fm = FileManager.default
        var candidateDirs: [URL] = [
            directory.appendingPathComponent("Frameworks", isDirectory: true),
            binaryURL.deletingLastPathComponent().appendingPathComponent("Frameworks", isDirectory: true)
        ]
        // 去重
        var visited = Set<String>()
        candidateDirs = candidateDirs.filter { visited.insert($0.standardizedFileURL.path).inserted }

        for fwRoot in candidateDirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fwRoot.path, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let items = try? fm.contentsOfDirectory(at: fwRoot, includingPropertiesForKeys: nil) else { continue }

            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let depBinary: URL?
                if item.pathExtension == "framework" {
                    depBinary = frameworkExecutable(in: item)
                } else if item.pathExtension == "dylib" {
                    depBinary = item
                } else {
                    depBinary = nil
                }
                guard let depURL = depBinary else { continue }
                let key = depURL.lastPathComponent
                if loadedDependencyHandles[key] != nil { continue }

                if let handle = dlopen(depURL.path, RTLD_LAZY | RTLD_GLOBAL) {
                    loadedDependencyHandles[key] = handle
                    log("[\(pluginID)] 预载私有依赖：\(key)", level: .info)
                } else {
                    let err = String(cString: dlerror())
                    log("[\(pluginID)] 预载私有依赖失败（\(key)）：\(err)", level: .warn)
                }
            }
        }
    }

    private func locateBinary(manifest: GnoixPluginManifest, directory: URL) -> URL? {
        let fm = FileManager.default

        // 0. 显式指定（用户安装的插件可在 manifest.json 里写 binaryPath）
        if let relative = manifest.binaryPath {
            let url = directory.appendingPathComponent(relative)
            if fm.fileExists(atPath: url.path) { return url }
            log("[\(manifest.id)] manifest.binaryPath=(\(relative)) 不存在，回退自动探测", level: .warn)
        }

        // 1. directory 本身就是 .framework
        if directory.pathExtension == "framework" {
            if let url = frameworkExecutable(in: directory) { return url }
        }

        // 2. directory 是插件目录，里面找 *.framework / *.dylib
        if let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "framework" {
                if let url = frameworkExecutable(in: item) { return url }
            }
            for item in items where item.pathExtension == "dylib" {
                return item
            }
        }
        return nil
    }

    /// 读取 framework 内的可执行文件：优先 CFBundleExecutable，回退目录同名文件
    private func frameworkExecutable(in frameworkURL: URL) -> URL? {
        let fm = FileManager.default
        let plistURL = frameworkURL.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let exe = plist["CFBundleExecutable"] as? String {
            let url = frameworkURL.appendingPathComponent(exe)
            if fm.fileExists(atPath: url.path) { return url }
        }
        let fallback = frameworkURL.appendingPathComponent(frameworkURL.deletingPathExtension().lastPathComponent)
        return fm.fileExists(atPath: fallback.path) ? fallback : nil
    }

    private static let signStampFilename = ".gnoix_sign_stamp"

    private struct ResolvedSigningCredentials {
        let p12Data: Data
        let password: String
        let provisionPath: String?
        let label: String
    }

    /// 智能解析与当前宿主同源的签名凭据：
    /// 同时兼容「独立导入的企业证书 / 一年分发证书 (CustomCert.p12)」与「7天个人免 JIT 证书 (LCCertificateData)」，
    /// 并优先挑选与宿主 embedded.mobileprovision Team ID 严格一致的证书，确保非越狱真机 dlopen 稳定通过 AMFI 校验。
    private func resolvePluginSigningCredentials() -> ResolvedSigningCredentials? {
        let hostTeamID = SigningEngine.shared.getCurrentAppTeamIdentifier()?.uppercased()
        var candidates: [(cred: ResolvedSigningCredentials, teamID: String?)] = []

        // 候选 1：用户主动导入的独立定制证书（企业证书 / 一年个人分发证书 / Ad-Hoc 证书）
        if let custom = SigningEngine.shared.getActiveCustomSigningCredentials(),
           let data = try? Data(contentsOf: URL(fileURLWithPath: custom.p12Path)),
           data.count >= 500,
           ZSignBridge.verifyP12Data(data, password: custom.password) {
            let info = GnoixContainerManager.getP12CertificateInfo(p12Data: data, password: custom.password)
            candidates.append((
                ResolvedSigningCredentials(
                    p12Data: data,
                    password: custom.password,
                    provisionPath: custom.provisionPath,
                    label: "独立分发/企业证书"
                ),
                info.teamId?.uppercased()
            ))
        }

        // 候选 2：沙盒容器免 JIT 证书（个人 Apple ID 7天签或单独导入容器的 P12）
        let ud = UserDefaults.standard
        if let jitData = ud.data(forKey: UDKey.Container.certificateData), jitData.count >= 500 {
            let storedPass = GnoixContainerManager.loadJITLessCertificatePassword()
            let passCandidates: [String] = storedPass.isEmpty ? ["", "password"] : [storedPass, "", "password"]
            if let validPass = passCandidates.first(where: { ZSignBridge.verifyP12Data(jitData, password: $0) }) {
                let info = GnoixContainerManager.getP12CertificateInfo(p12Data: jitData, password: validPass)
                candidates.append((
                    ResolvedSigningCredentials(
                        p12Data: jitData,
                        password: validPass,
                        provisionPath: GnoixContainerManager.shared.getEffectiveContainerProvisionPath(),
                        label: "容器免 JIT 证书"
                    ),
                    info.teamId?.uppercased()
                ))
            }
        }

        guard !candidates.isEmpty else { return nil }

        // 优先命中与宿主真实 Team ID 完全一致的证书（避免 7 天证书与一年分发/企业证书混用）
        if let hostTeamID, !hostTeamID.isEmpty,
           let matched = candidates.first(where: { $0.teamID == hostTeamID }) {
            return matched.cred
        }
        return candidates[0].cred
    }

    /// 流式计算文件内容的 SHA256（分块读取，避免把整个二进制载入内存）
    private func sha256Hex(ofFileAt url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 256 * 1024)
            } catch {
                return nil
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().compactMap { String(format: "%02x", $0) }.joined()
    }

    /// 计算当前外部插件的签名指纹（v2：实际选中的 P12 哈希 + 宿主 BundleID + 插件版本 + 主二进制内容 SHA256）
    /// v2 起指纹绑定二进制内容本身：同 id/版本/大小的内容替换会使旧签名戳失效并触发重签；
    /// 旧版仅以文件大小为内容标识的戳会因前缀与格式变化自动失效，升级后首次加载全量重签一次。
    private func computeSigningFingerprint(manifest: GnoixPluginManifest, binaryURL: URL) -> String? {
        guard let cred = resolvePluginSigningCredentials() else {
            return nil
        }
        guard let contentHash = sha256Hex(ofFileAt: binaryURL) else {
            return nil
        }
        let certHash = SHA256.hash(data: cred.p12Data).compactMap { String(format: "%02x", $0) }.joined()
        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
        return "v2|\(certHash)|\(hostBundleId)|\(manifest.id)|\(manifest.version)|\(contentHash)"
    }

    private func isSignatureCacheValid(directory: URL, manifest: GnoixPluginManifest, binaryURL: URL) -> Bool {
        guard let expected = computeSigningFingerprint(manifest: manifest, binaryURL: binaryURL) else {
            return false
        }
        let stampURL = directory.appendingPathComponent(Self.signStampFilename)
        guard let saved = try? String(contentsOf: stampURL, encoding: .utf8) else {
            return false
        }
        return saved.trimmingCharacters(in: .whitespacesAndNewlines) == expected
    }

    private func writeSignatureStamp(directory: URL, manifest: GnoixPluginManifest, binaryURL: URL) {
        guard let fingerprint = computeSigningFingerprint(manifest: manifest, binaryURL: binaryURL) else { return }
        let stampURL = directory.appendingPathComponent(Self.signStampFilename)
        try? fingerprint.write(to: stampURL, atomically: true, encoding: .utf8)
    }

    private func resignIfPossible(directory: URL, manifest: GnoixPluginManifest? = nil, binaryURL: URL? = nil) -> Bool {
        guard let cred = resolvePluginSigningCredentials() else {
            return false
        }
        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
        do {
            try ZSignBridge.signContainerMachOFiles(
                directory.path,
                p12Data: cred.p12Data,
                password: cred.password,
                provisionPath: cred.provisionPath,
                bundleId: hostBundleId
            )
            if let manifest, let binaryURL {
                writeSignatureStamp(directory: directory, manifest: manifest, binaryURL: binaryURL)
            }
            log("已使用[\(cred.label)]完成插件递归重签：\(directory.lastPathComponent)", level: .info)
            return true
        } catch {
            log("使用[\(cred.label)]重签失败：\(error.localizedDescription)", level: .error)
            return false
        }
    }

    /// 当用户新导入/更换企业证书或一年分发证书后，立即用新证书重签全部已安装的外部插件
    public func resignAllInstalledPluginsIfNeeded() {
        let discovered = discover().filter { $0.source == .installed }
        for item in discovered {
            let binaryURL = locateBinary(manifest: item.manifest, directory: item.directory)
            _ = resignIfPossible(directory: item.directory, manifest: item.manifest, binaryURL: binaryURL)
        }
    }

    private func log(_ message: String, level: SystemLogLevel) {
        SystemLogManager.shared.log(message, level: level, tag: "PluginLoader")
    }

    // MARK: - 安装 / 卸载（供插件管理 UI 调用）

    /// 安装外部插件：支持 `.gnoixplugin` / `.zip` 压缩包，以及 `.framework` 或插件目录
    @discardableResult
    public func installPlugin(from sourceURL: URL) throws -> GnoixPluginManifest {
        let fm = FileManager.default
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let tempStage = fm.temporaryDirectory.appendingPathComponent("GnoixPluginImport-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempStage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempStage) }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir) else {
            throw GnoixPluginInstallError.invalidPackage("找不到所选文件")
        }

        let stagingRoot: URL
        if !isDir.boolValue {
            let ext = sourceURL.pathExtension.lowercased()
            guard ext == "gnoixplugin" || ext == "zip" else {
                // 最容易发生的是把「沙盒插件」(.dylib/.deb) 误选到这里，直接给出正确去处而不是泛化报错
                if ext == "dylib" || ext == "deb" {
                    throw GnoixPluginInstallError.invalidPackage("这是沙盒插件（.\(ext)），用于注入沙盒应用，不是 Gnoix 宿主插件。\n请在「容器/自签 → 应用详情 → 沙盒插件」或「沙盒设置 → 公共沙盒插件库」中导入。")
                }
                throw GnoixPluginInstallError.invalidPackage("仅支持 .gnoixplugin、.zip 或 .framework 目录")
            }
            try fm.unzipItem(at: sourceURL, to: tempStage)
            stagingRoot = unwrapSingleContainerDirIfNeeded(in: tempStage)
        } else {
            let copied = tempStage.appendingPathComponent(sourceURL.lastPathComponent, isDirectory: true)
            try fm.copyItem(at: sourceURL, to: copied)
            stagingRoot = copied
        }

        guard let manifest = readManifest(in: stagingRoot) else {
            throw GnoixPluginInstallError.invalidPackage("未找到有效的 manifest.json 或带 GnoixPluginID 的 Info.plist")
        }
        guard manifest.apiVersion == Self.apiVersion else {
            throw GnoixPluginInstallError.incompatibleAPI(pluginVersion: manifest.apiVersion, hostVersion: Self.apiVersion)
        }
        guard locateBinary(manifest: manifest, directory: stagingRoot) != nil else {
            throw GnoixPluginInstallError.invalidPackage("插件包内缺少可加载的 .framework 或 .dylib")
        }

        try fm.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let folderName = (stagingRoot.pathExtension == "framework")
            ? stagingRoot.lastPathComponent
            : manifest.id
        let destURL = pluginsDirectory.appendingPathComponent(folderName, isDirectory: true)

        // 若同一 id 曾以不同目录名安装过，先清理旧目录避免重复
        if let existing = discover().first(where: { $0.source == .installed && $0.manifest.id == manifest.id }),
           existing.directory.standardizedFileURL != destURL.standardizedFileURL {
            try? fm.removeItem(at: existing.directory)
        }
        if fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        try fm.copyItem(at: stagingRoot, to: destURL)

        // 确保导入后默认处于启用状态
        var disabled = disabledPluginIDs
        disabled.remove(manifest.id)
        UserDefaults.standard.set(Array(disabled).sorted(), forKey: Self.disabledPluginsDefaultsKey)

        // 顺带尝试预重签并写入签名缓存（没有证书时也不报错，启动加载时再重试）
        let installedBinary = locateBinary(manifest: manifest, directory: destURL)
        _ = resignIfPossible(directory: destURL, manifest: manifest, binaryURL: installedBinary)

        needsRestartToApplyChanges = true
        refreshDiscoveredRecords()
        log("[\(manifest.id)] ✅ 已安装外部插件 \(manifest.name) v\(manifest.version)", level: .info)
        return manifest
    }

    /// 卸载外部安装的插件（内嵌插件不可卸载，只能禁用）
    public func uninstallPlugin(id: String) throws {
        guard let record = records.first(where: { $0.id == id && $0.source == .installed }) else { return }
        try FileManager.default.removeItem(at: record.directory)
        var disabled = disabledPluginIDs
        disabled.remove(id)
        UserDefaults.standard.set(Array(disabled).sorted(), forKey: Self.disabledPluginsDefaultsKey)
        needsRestartToApplyChanges = true
        refreshDiscoveredRecords()
        log("[\(id)] 🗑️ 已卸载外部插件 \(record.name)", level: .info)
    }

    /// 兼容旧调用
    public func install(from source: URL) throws -> URL {
        let manifest = try installPlugin(from: source)
        return pluginsDirectory.appendingPathComponent(manifest.id, isDirectory: true)
    }

    /// 解压 zip 后若顶层只有一个非 .framework 的包装文件夹（排除 __MACOSX），自动向内展开一层
    private func unwrapSingleContainerDirIfNeeded(in dir: URL) -> URL {
        if readManifest(in: dir) != nil { return dir }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return dir
        }
        let meaningful = items.filter { $0.lastPathComponent != "__MACOSX" }
        if meaningful.count == 1 {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: meaningful[0].path, isDirectory: &isDir), isDir.boolValue {
                return meaningful[0]
            }
        }
        return dir
    }
}
