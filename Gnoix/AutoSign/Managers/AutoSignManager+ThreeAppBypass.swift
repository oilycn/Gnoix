import Foundation
import GnoixPluginKit

@MainActor
extension AutoSignManager {
    /// 判断底层 installd / installation_proxy 返回错误是否为免费 Apple ID 的 3 应用上限。
    public func isFreeDevelopmentAppLimitError(_ rawError: String) -> Bool {
        let lower = rawError.lowercased()
        if lower.contains("maximum number of apps for free development") ||
            lower.contains("maximumnumberoffreedevelopment") ||
            lower.contains("exceeded the maximum number of apps") ||
            lower.contains("maximum number of installed apps") ||
            lower.contains("maximumnumberofinstalledapps") ||
            lower.contains("more than 3") {
            return true
        }
        if lower.contains("free") &&
            (lower.contains("limit") || lower.contains("maximum") || lower.contains("exceeded")) &&
            (lower.contains("profile") || lower.contains("development") || lower.contains("app")) {
            return true
        }
        return false
    }

    public var threeAppBypassProvider: GnoixThreeAppBypassProviding? {
        GnoixPluginCapabilityRegistry.shared.currentThreeAppBypassProvider()
    }

    public var isAutoThreeAppBypassAvailable: Bool {
        config.autoThreeAppBypassEnabled && threeAppBypassProvider != nil
    }

    /// 安装被 3 应用上限拦截时调用：自动执行插件突破链路，返回是否值得重试安装。
    @discardableResult
    public func attemptAutoThreeAppBypassIfNeeded(
        errorText: String,
        appName: String
    ) async -> (attempted: Bool, succeeded: Bool, message: String) {
        guard isFreeDevelopmentAppLimitError(errorText) else {
            return (false, false, "")
        }
        guard config.autoThreeAppBypassEnabled else {
            logSigning(">>> ℹ️ 检测到免费 Apple ID 3 应用上限，但设置中已关闭「自动突破」，跳过自动处理")
            return (false, false, "已关闭自动突破")
        }
        guard let provider = threeAppBypassProvider else {
            let msg = "检测到免费 Apple ID 3 应用上限，但未安装/启用 3 App 自动突破插件"
            logSigning(">>> ⚠️ \(msg)")
            return (false, false, msg)
        }

        logSigning(">>> 🔓 检测到《\(appName)》安装被 3 应用上限拦截，正在自动执行 3 App 突破...")
        statusMessage = "检测到 3 应用限制，正在自动执行突破..."
        do {
            let result = try await provider.executeBypass(allowNetwork: config.allowThreeAppBypassProfileNetwork)
            if result.success {
                logSigning(">>> ✅ 3 App 自动突破完成：\(result.message)，正在重试写入桌面...")
                statusMessage = "突破完成，正在重试安装《\(appName)》..."
                return (true, true, result.message)
            } else {
                logSigning(">>> ⚠️ 3 App 自动突破未成功：\(result.message)")
                return (true, false, result.message)
            }
        } catch {
            let msg = error.localizedDescription
            logSigning(">>> ❌ 3 App 自动突破失败：\(msg)")
            return (true, false, msg)
        }
    }
}
