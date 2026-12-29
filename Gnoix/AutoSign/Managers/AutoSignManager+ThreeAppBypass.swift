import Foundation
import GnoixPluginKit

@MainActor
private var gThreeAppBypassInFlight: Bool = false

@MainActor
extension AutoSignManager {
    /// 独立词边界正则：匹配 `more than 3`，避免误命中 `more than 300MB` / `more than 30s` 等无关文案。
    private static let moreThanThreeRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"\bmore\s+than\s+3\b"#, options: [.caseInsensitive])
    }()

    /// 判断底层 installd / installation_proxy 返回错误是否为免费 Apple ID 的 3 应用上限。
    public func isFreeDevelopmentAppLimitError(_ rawError: String) -> Bool {
        let lower = rawError.lowercased()
        // 1. 苹果官方明确上限短语
        if lower.contains("maximum number of apps for free development") ||
            lower.contains("maximumnumberoffreedevelopment") ||
            lower.contains("exceeded the maximum number of apps") ||
            lower.contains("maximum number of installed apps") ||
            lower.contains("maximumnumberofinstalledapps") ||
            lower.contains("maximum number of apps for free provisioning") ||
            lower.contains("free development profiles") {
            return true
        }
        // 2. "more than 3" 必须满足词边界，且同一段文本内必须带应用/安装/描述文件语境词
        if let regex = Self.moreThanThreeRegex {
            let range = NSRange(lower.startIndex..<lower.endIndex, in: lower)
            if regex.firstMatch(in: lower, options: [], range: range) != nil {
                let contextTokens = ["app", "application", "profile", "development", "sideload", "installd", "installed"]
                if contextTokens.contains(where: { lower.contains($0) }) {
                    return true
                }
            }
        }
        // 3. 收紧 free 组合规则：排除 "free disk space limit exceeded for app" 等磁盘空间误报
        if lower.contains("free") &&
            (lower.contains("limit") || lower.contains("maximum") || lower.contains("exceeded")) &&
            (lower.contains("development") ||
             lower.contains("provisioning") ||
             lower.contains("free profile") ||
             lower.contains("free apple")) {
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
        appName: String,
        isFreeAppleIDRoute: Bool = true,
        timeoutSeconds: TimeInterval = 45.0
    ) async -> (attempted: Bool, succeeded: Bool, message: String) {
        // 仅在免费个人 Apple ID 签名路由下才允许触发自动突破；独立 P12 / 企业 / 付费开发者账号一律跳过
        guard isFreeAppleIDRoute, !isAdHocDirectSignMode else {
            return (false, false, "")
        }
        if AppleAuthService.shared.lastResolvedTeamIsPaidDeveloper {
            logSigning(">>> ℹ️ 当前签名团队为付费开发者账号，跳过 3 App 自动突破")
            return (false, false, "")
        }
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
        guard !gThreeAppBypassInFlight else {
            let msg = "已有 3 App 突破任务在执行中，跳过重复触发"
            logSigning(">>> ⚠️ \(msg)")
            return (true, false, msg)
        }

        gThreeAppBypassInFlight = true
        defer { gThreeAppBypassInFlight = false }

        let allowNetwork = config.allowThreeAppBypassProfileNetwork
        let effectiveTimeout = max(5.0, timeoutSeconds)
        logSigning(">>> 🔓 检测到《\(appName)》安装被 3 应用上限拦截，正在自动执行 3 App 突破（超时 \(Int(effectiveTimeout))s）...")
        statusMessage = "检测到 3 应用限制，正在自动执行突破..."

        do {
            let result = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: GnoixThreeAppBypassResult.self) { group in
                    group.addTask {
                        try await provider.executeBypass(allowNetwork: allowNetwork)
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64(effectiveTimeout * 1_000_000_000))
                        provider.cancelCurrentRun()
                        throw NSError(
                            domain: "GnoixThreeAppBypass",
                            code: -1001,
                            userInfo: [NSLocalizedDescriptionKey: "3 App 自动突破超时（超过 \(Int(effectiveTimeout)) 秒），已请求取消"]
                        )
                    }
                    guard let first = try await group.next() else {
                        throw NSError(
                            domain: "GnoixThreeAppBypass",
                            code: -1002,
                            userInfo: [NSLocalizedDescriptionKey: "3 App 自动突破未返回结果"]
                        )
                    }
                    group.cancelAll()
                    return first
                }
            } onCancel: {
                provider.cancelCurrentRun()
            }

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
