import Foundation
import Combine
import CryptoKit
import ZIPFoundation
import GnoixPluginKit

/// VPN 扩展组件（GnoixProxyTunnel.appex）的按需下载、持久化与内嵌重签管理器。
///
/// 主 IPA 不再内置约 11MB（压缩后）的 sing-box / Libbox 扩展；P12 宿主可按需下载本组件，
/// 随后通过「内嵌并重签覆盖安装」把扩展写入 Gnoix.app/PlugIns/。
@MainActor
public final class ProxyVPNExtensionManager: ObservableObject {
    public static let shared = ProxyVPNExtensionManager()

    public static let storageFolderName = "GnoixVPNExtension"
    public static let downloadURL = URL(string: "https://update.gnoix.com/plugins/GnoixVPNExtension.zip")!

    @Published public private(set) var isWorking: Bool = false
    @Published public private(set) var statusMessage: String? = nil
    @Published public private(set) var lastError: String? = nil

    private init() {}

    public var storageDirectoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent(Self.storageFolderName, isDirectory: true)
    }

    public var storedExtensionURL: URL? {
        let url = storageDirectoryURL.appendingPathComponent(ProxySharedConstants.extensionBundleName, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue,
              FileManager.default.fileExists(atPath: url.appendingPathComponent("Info.plist").path) else {
            return nil
        }
        return url
    }

    public var hasStoredExtension: Bool {
        storedExtensionURL != nil
    }

    /// 当前已内嵌到宿主 `PlugIns/GnoixProxyTunnel.appex` 的版本文案，未内嵌返回 nil。
    public var installedExtensionVersionText: String? {
        guard let infoURL = Bundle.main.builtInPlugInsURL?
            .appendingPathComponent(ProxySharedConstants.extensionBundleName, isDirectory: true)
            .appendingPathComponent("Info.plist"),
              let data = try? Data(contentsOf: infoURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        let short = (plist["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let build = (plist["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !short.isEmpty && !build.isEmpty {
            return "v\(short) (Build \(build))"
        } else if !short.isEmpty {
            return "v\(short)"
        } else if !build.isEmpty {
            return "Build \(build)"
        }
        return nil
    }

    /// 清理非进行中的进度/错误提示。
    public func clearFeedback() {
        guard !isWorking else { return }
        statusMessage = nil
        lastError = nil
    }

    // MARK: - 下载 / 导入

    private static func log(_ message: String, level: SystemLogLevel = .info) {
        SystemLogManager.shared.log("[VPN扩展] \(message)", level: level, tag: "VPNExtension")
    }

    /// 检查内嵌重签宿主所需的独立 P12 是否已导入，避免下载完成后才发现无法重签。
    private func preflightCredentialError() -> String? {
        guard SigningEngine.shared.getActiveCustomSigningCredentialsData() != nil else {
            return "请先在「自签 → 设置」导入含 VPN 权限的 P12 证书。"
        }
        return nil
    }

    /// 从官方 R2 下载 VPN 扩展包，保存到持久化源库后触发内嵌重签并拉起 OTA 安装。
    public func downloadAndInstall() async -> (success: Bool, message: String) {
        if let credentialError = preflightCredentialError() {
            lastError = credentialError
            statusMessage = nil
            Self.log(credentialError, level: .warn)
            return (false, credentialError)
        }
        guard beginWorking(status: "正在下载 VPN 扩展组件...") else {
            return (false, lastError ?? "当前有任务正在执行")
        }
        defer { isWorking = false }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("GnoixVPNExtDownload-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            Self.log("开始下载 \(Self.downloadURL.absoluteString)")
            var request = URLRequest(url: Self.downloadURL)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 60
            // 使用 data(for:) 直接拿到完整字节并落盘，规避 download(for:) 临时文件在部分系统上过早失效的问题
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw NSError(domain: "ProxyVPNExtension", code: 11, userInfo: [
                    NSLocalizedDescriptionKey: "下载 VPN 扩展组件失败 (HTTP \(code))，请检查网络后重试。"
                ])
            }
            guard !data.isEmpty else {
                throw NSError(domain: "ProxyVPNExtension", code: 12, userInfo: [
                    NSLocalizedDescriptionKey: "下载的 VPN 扩展组件为空文件，请稍后重试。"
                ])
            }
            guard data.count <= 64 * 1024 * 1024 else {
                throw NSError(domain: "ProxyVPNExtension", code: 13, userInfo: [
                    NSLocalizedDescriptionKey: "下载的 VPN 扩展组件体积异常（超过 64 MB），已终止安装。"
                ])
            }
            let sha256Hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let localZip = tempDir.appendingPathComponent("GnoixVPNExtension.zip")
            try data.write(to: localZip, options: .atomic)
            statusMessage = "下载完成，正在校验并解压 VPN 扩展..."
            Self.log("下载完成，大小 \(data.count) 字节，SHA-256=\(sha256Hex)，开始校验与解压")
            return try await installPackageCore(from: localZip)
        } catch {
            let msg = error.localizedDescription
            Self.log("下载/安装失败: \(msg)", level: .error)
            lastError = msg
            statusMessage = nil
            return (false, msg)
        }
    }

    /// 从用户选择的 `.zip` / `.gnoixvpnext` / `.appex` 文件导入并安装 VPN 扩展。
    public func importPackage(from sourceURL: URL) async -> (success: Bool, message: String) {
        if let credentialError = preflightCredentialError() {
            lastError = credentialError
            statusMessage = nil
            Self.log(credentialError, level: .warn)
            return (false, credentialError)
        }
        guard beginWorking(status: "正在解析 VPN 扩展包...") else {
            return (false, lastError ?? "当前有任务正在执行")
        }
        defer { isWorking = false }
        do {
            Self.log("开始导入本地扩展包: \(sourceURL.lastPathComponent)")
            return try await installPackageCore(from: sourceURL)
        } catch {
            let msg = error.localizedDescription
            Self.log("导入失败: \(msg)", level: .error)
            lastError = msg
            statusMessage = nil
            return (false, msg)
        }
    }

    private func beginWorking(status: String) -> Bool {
        guard !isWorking else { return false }
        isWorking = true
        statusMessage = status
        lastError = nil
        return true
    }

    private func installPackageCore(from sourceURL: URL) async throws -> (success: Bool, message: String) {
        let stagedAppex = try await Task.detached(priority: .userInitiated) {
            try Self.stageValidatedAppex(from: sourceURL)
        }.value
        defer { try? FileManager.default.removeItem(at: stagedAppex.deletingLastPathComponent()) }

        statusMessage = "扩展包校验通过，正在保存到持久化组件库..."
        let dest = storageDirectoryURL.appendingPathComponent(ProxySharedConstants.extensionBundleName, isDirectory: true)
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let parent = dest.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.copyItem(at: stagedAppex, to: dest)
            ProxySharedConstants.applySensitiveFileProtection(at: dest.appendingPathComponent("Info.plist"))
        }.value
        Self.log("扩展组件已保存到持久化组件库，开始内嵌重签")

        if ProxyVPNManager.shared.isEnabled {
            statusMessage = "正在断开当前 VPN 以准备覆盖重签..."
            _ = await ProxyVPNManager.shared.stopAndWaitUntilDisconnected()
        }

        statusMessage = "扩展组件已保存，正在内嵌并重签宿主..."
        let embedResult = await AutoSignManager.shared.embedVPNExtensionAndInstallViaOTA { [weak self] step, _ in
            self?.statusMessage = step
        }
        if embedResult.success {
            Self.log("内嵌重签完成: \(embedResult.message)")
            statusMessage = embedResult.message
            lastError = nil
        } else {
            Self.log("内嵌重签失败: \(embedResult.message)", level: .error)
            statusMessage = nil
            lastError = embedResult.message
        }
        return embedResult
    }

    nonisolated private static func stageValidatedAppex(from sourceURL: URL) throws -> URL {
        let fm = FileManager.default
        let stageDir = fm.temporaryDirectory.appendingPathComponent("GnoixVPNExtImport-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)

        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir)
        guard exists else {
            try? fm.removeItem(at: stageDir)
            throw NSError(domain: "ProxyVPNExtension", code: 1, userInfo: [NSLocalizedDescriptionKey: "VPN 扩展包文件不存在"])
        }

        let extractedDir: URL
        if isDir.boolValue && sourceURL.pathExtension.lowercased() == "appex" {
            extractedDir = stageDir
            try fm.copyItem(at: sourceURL, to: stageDir.appendingPathComponent(sourceURL.lastPathComponent, isDirectory: true))
        } else {
            let ext = sourceURL.pathExtension.lowercased()
            guard ext == "zip" || ext == "gnoixvpnext" || ext == "gnoixappex" else {
                try? fm.removeItem(at: stageDir)
                throw NSError(domain: "ProxyVPNExtension", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "仅支持 .zip / .gnoixvpnext / .appex 格式的 VPN 扩展包"
                ])
            }
            let localArchive = try DocumentPickerHelper.stageFileToSandboxSafely(
                from: sourceURL,
                subdirectory: "GnoixVPNExtStage-\(UUID().uuidString)"
            )
            defer { try? fm.removeItem(at: localArchive.deletingLastPathComponent()) }
            extractedDir = stageDir.appendingPathComponent("extracted", isDirectory: true)
            try fm.createDirectory(at: extractedDir, withIntermediateDirectories: true)
            try fm.unzipItem(at: localArchive, to: extractedDir)
        }

        guard let appexURL = Self.findAppex(in: extractedDir) else {
            try? fm.removeItem(at: stageDir)
            throw NSError(domain: "ProxyVPNExtension", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "扩展包内未找到 GnoixProxyTunnel.appex"
            ])
        }

        let infoURL = appexURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let executable = plist["CFBundleExecutable"] as? String,
              fm.fileExists(atPath: appexURL.appendingPathComponent(executable).path),
              let extensionInfo = plist["NSExtension"] as? [String: Any],
              (extensionInfo["NSExtensionPointIdentifier"] as? String) == "com.apple.networkextension.packet-tunnel" else {
            try? fm.removeItem(at: stageDir)
            throw NSError(domain: "ProxyVPNExtension", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "无效的 VPN 扩展组件：缺少 Packet Tunnel 扩展声明或可执行文件"
            ])
        }

        // 清理可能残留的旧签名/旧描述文件，统一由宿主重签阶段重新写入
        try? fm.removeItem(at: appexURL.appendingPathComponent("_CodeSignature"))
        try? fm.removeItem(at: appexURL.appendingPathComponent("embedded.mobileprovision"))
        return appexURL
    }

    nonisolated private static func findAppex(in directory: URL) -> URL? {
        let fm = FileManager.default
        if directory.pathExtension.lowercased() == "appex" { return directory }
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return nil
        }
        for case let url as URL in enumerator where url.pathExtension.lowercased() == "appex" {
            return url
        }
        return nil
    }

    // MARK: - 签名描述文件匹配

    /// 从候选描述文件中解析出可签名 `GnoixProxyTunnel.appex` 的一份：
    /// 优先选择含 VPN 权限、未过期、团队一致且 App ID 匹配扩展 Bundle ID 的描述文件；
    /// 若没有匹配扩展 App ID 的通配/专属描述文件，则兼容旧版单描述文件行为，
    /// 回退使用团队一致且含 `packet-tunnel-provider` 权限的宿主主描述文件。
    nonisolated public static func compatibleProvisionData(
        forExtensionBundleID extensionBundleID: String,
        allowedTeamIDs: Set<String>,
        candidates: [Data?]
    ) -> Data? {
        var fallback: Data?
        var fallbackPattern = ""
        for case let data? in candidates {
            guard let meta = SigningEngine.parseProvisionMetadata(from: data) else { continue }
            if let exp = meta.expirationDate, exp <= Date() { continue }
            guard meta.hasVPN else { continue }
            if !allowedTeamIDs.isEmpty && !meta.teamID.isEmpty && !allowedTeamIDs.contains(meta.teamID.uppercased()) {
                continue
            }
            if SigningEngine.provisionAppID(meta.bundleIDPattern, matches: extensionBundleID) {
                return data
            }
            if fallback == nil {
                fallback = data
                fallbackPattern = meta.bundleIDPattern
            }
        }
        if fallback != nil {
            if fallbackPattern.contains("*") {
                NSLog("[ProxyVPNExtension] 未找到匹配 %@ 的专属描述文件，回退使用通配 VPN 描述文件 (pattern=%@)", extensionBundleID, fallbackPattern)
            } else {
                NSLog("[ProxyVPNExtension] ⚠️ 未找到匹配 %@ 的专属或通配描述文件，回退至显式主描述文件 (pattern=%@)，安装时可能因 App ID 不匹配被拒", extensionBundleID, fallbackPattern)
            }
        }
        return fallback
    }

    nonisolated public static func currentEmbeddedExtensionProvisionData() -> Data? {
        let url = Bundle.main.builtInPlugInsURL?
            .appendingPathComponent(ProxySharedConstants.extensionBundleName, isDirectory: true)
            .appendingPathComponent("embedded.mobileprovision")
        guard let url, let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return data
    }
}
