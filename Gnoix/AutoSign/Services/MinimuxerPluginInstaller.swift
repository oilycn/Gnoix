import Foundation
import Combine
import GnoixPluginKit

/// iOS 17.4 以下系统所需的 MinimuxerPlugin 按需下载与导入管理器。
/// 宿主主 IPA 已移除 Minimuxer 静态库，低于 iOS 17.4 时需提示用户安装该动态插件。
@MainActor
public final class MinimuxerPluginInstaller: ObservableObject {
    public static let shared = MinimuxerPluginInstaller()

    public static let downloadURL = URL(string: "https://update.gnoix.com/plugins/MinimuxerPlugin.gnoixplugin")!
    public static let pluginID = "minimuxer"

    @Published public private(set) var isWorking: Bool = false
    @Published public private(set) var statusMessage: String? = nil
    @Published public private(set) var lastError: String? = nil

    private init() {}

    /// 当前系统是否低于 iOS 17.4（旧版 Lockdown/Minimuxer 通道的适用范围）。
    public static var isPre174: Bool {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return version.majorVersion < 17 || (version.majorVersion == 17 && version.minorVersion < 4)
    }

    /// 当前系统是否需要安装 MinimuxerPlugin。
    public static var needsPlugin: Bool {
        isPre174 && !MinimuxerService.shared.isAvailable
    }

    /// 从官网下载 MinimuxerPlugin 并导入到宿主插件源库。
    /// 分发证书宿主仍需在「设置 → Gnoix 插件」点击「内嵌插件并重签安装」后生效。
    public func downloadAndImport() async -> (success: Bool, message: String) {
        guard !isWorking else {
            return (false, lastError ?? "正在下载导入中，请稍候...")
        }
        if MinimuxerService.shared.isAvailable {
            let msg = "MinimuxerPlugin 已加载，无需重复安装。"
            statusMessage = msg
            lastError = nil
            return (true, msg)
        }

        isWorking = true
        statusMessage = "正在下载 MinimuxerPlugin..."
        lastError = nil
        defer { isWorking = false }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("MinimuxerPlugin-\(UUID().uuidString).gnoixplugin")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            var request = URLRequest(url: Self.downloadURL)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 60
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw NSError(domain: "MinimuxerPluginInstaller", code: 11, userInfo: [
                    NSLocalizedDescriptionKey: "下载 MinimuxerPlugin 失败 (HTTP \(code))，请检查网络后重试。"
                ])
            }
            guard !data.isEmpty else {
                throw NSError(domain: "MinimuxerPluginInstaller", code: 12, userInfo: [
                    NSLocalizedDescriptionKey: "下载的 MinimuxerPlugin 为空文件，请稍后重试。"
                ])
            }
            try data.write(to: tempURL, options: .atomic)

            let manifest = try await ModulePluginLoader.shared.installPluginAsync(from: tempURL, expectedID: Self.pluginID)
            let message: String
            let logLevel: SystemLogLevel
            if ModulePluginLoader.shared.requiresBundleEmbedToLoadPlugins {
                message = "「\(manifest.name)」v\(manifest.version) 已下载并暂存。\n当前为分发证书宿主，请前往「设置 → Gnoix 插件」点击「内嵌插件并重签安装」，完成后重新打开即可使用。"
                logLevel = .info
            } else if let resignNotice = ModulePluginLoader.shared.lastInstallResignNotice, !resignNotice.isEmpty {
                message = "「\(manifest.name)」v\(manifest.version) 已下载并保存。\n\n\(resignNotice)"
                logLevel = .warn
            } else {
                message = "「\(manifest.name)」v\(manifest.version) 已下载并完成重签。\n请彻底关闭并重新打开 Gnoix 后生效。"
                logLevel = .info
            }
            statusMessage = message
            lastError = nil
            SystemLogManager.shared.log("[Minimuxer] \(message)", level: logLevel, tag: "MinimuxerPlugin")
            return (true, message)
        } catch {
            let msg = "下载或导入 MinimuxerPlugin 失败：\(error.localizedDescription)"
            statusMessage = nil
            lastError = msg
            SystemLogManager.shared.log("[Minimuxer] \(msg)", level: .error, tag: "MinimuxerPlugin")
            return (false, msg)
        }
    }
}
