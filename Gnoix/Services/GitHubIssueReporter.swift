//
//  GitHubIssueReporter.swift
//  Gnoix
//
//  用 GitHub Issue 替代原端内一键 BUG 上传。
//  打开 Issue 前会把应用/设备信息、最近诊断日志复制到剪贴板，用户直接在 Issue 正文粘贴即可。
//

import Foundation
import UIKit
import GnoixPluginKit

@MainActor
public enum GitHubIssueReporter {
    /// 打开预填好模板的 GitHub 新建 Issue 页面，并把完整诊断信息复制到剪贴板。
    public static func openNewIssue() {
        let diagnostic = buildDiagnosticText()
        if !diagnostic.isEmpty {
            UIPasteboard.general.string = diagnostic
        }

        guard let url = makePrefilledIssueURL() else {
            openIssuesList()
            return
        }

        UIApplication.shared.open(url, options: [:]) { success in
            if !success {
                openIssuesList()
            }
        }
    }

    /// 仅打开 Issue 列表，不预填内容。
    public static func openIssuesList() {
        UIApplication.shared.open(GnoixGitHubLinks.issuesURL, options: [:], completionHandler: nil)
    }

    /// 生成可粘贴到 GitHub Issue 的诊断文本（不含 Apple ID、密码等敏感信息）。
    public static func buildDiagnosticText() -> String {
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "未知"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        let bundleID = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
        let device = UIDevice.current

        var lines: [String] = []
        lines.append("=== Gnoix GitHub Issue 诊断信息 ===")
        lines.append("App: v\(appVersion) (Build \(build))")
        lines.append("Bundle: \(bundleID)")
        lines.append("Device: \(device.model) / \(device.localizedModel)")
        lines.append("iOS: \(device.systemName) \(device.systemVersion)")
        lines.append("JIT: \(LCMachOHelper.isJITEnabled() ? "已开启" : "未开启")")
        lines.append("时间: \(ISO8601DateFormatter().string(from: Date()))")
        lines.append("")

        let logManager = SystemLogManager.shared
        lines.append(logManager.generateFullDiagnosticReport())

        if logManager.hasLastCrash, let crash = logManager.lastCrashDetails, !crash.isEmpty {
            lines.append("")
            lines.append("=== 上次闪退详情 ===")
            lines.append(crash)
        }

        // 控制剪贴板体积，避免超大日志导致 Issue 粘贴卡顿。
        let text = lines.joined(separator: "\n")
        let maxLength = 120_000
        if text.count > maxLength {
            return String(text.prefix(maxLength)) + "\n\n...(诊断信息过长，已截断)"
        }
        return text
    }

    private static func makePrefilledIssueURL() -> URL? {
        var components = URLComponents(url: GnoixGitHubLinks.newIssueURL, resolvingAgainstBaseURL: false)
        let body = """
        ### 问题描述

        <!-- 请尽量描述清楚：做了什么、期望什么、实际发生了什么 -->

        ### 复现步骤

        1.
        2.
        3.

        ### 诊断信息

        <!-- 完整诊断与最近日志已复制到剪贴板，请在这里粘贴（长按 → 粘贴） -->

        """

        components?.queryItems = [
            URLQueryItem(name: "title", value: "[Bug] "),
            URLQueryItem(name: "body", value: body)
        ]
        return components?.url
    }
}
