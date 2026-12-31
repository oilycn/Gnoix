//
//  GitHubStoreViews.swift
//  Gnoix
//
//  GitHub 关联搜索、仓库详情、Release IPA 安装与仓库订阅管理的完整 UI 组件。
//

import SwiftUI
import UIKit

// MARK: - 通用工具

func githubCompactCount(_ n: Int) -> String {
    if n >= 10_000 {
        return String(format: "%.1f万", Double(n) / 10_000.0)
    }
    return "\(n)"
}

enum GitHubLanguageStyle {
    static func color(for language: String?) -> Color {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return Color(UIColor.tertiaryLabel)
        }
        switch raw {
        case "swift":
            return Color(red: 0.95, green: 0.42, blue: 0.18)
        case "objective-c", "objective-c++":
            return Color(red: 0.26, green: 0.52, blue: 0.96)
        case "c", "c++":
            return Color(red: 0.34, green: 0.48, blue: 0.85)
        case "javascript":
            return Color(red: 0.90, green: 0.74, blue: 0.16)
        case "typescript":
            return Color(red: 0.20, green: 0.46, blue: 0.85)
        case "python":
            return Color(red: 0.22, green: 0.45, blue: 0.68)
        case "dart":
            return Color(red: 0.01, green: 0.66, blue: 0.89)
        case "kotlin":
            return Color(red: 0.50, green: 0.32, blue: 0.89)
        case "rust":
            return Color(red: 0.87, green: 0.44, blue: 0.22)
        case "go":
            return Color(red: 0.0, green: 0.68, blue: 0.82)
        case "shell", "bash":
            return Color(red: 0.33, green: 0.70, blue: 0.36)
        case "html":
            return Color(red: 0.89, green: 0.42, blue: 0.16)
        case "css":
            return Color(red: 0.35, green: 0.42, blue: 0.86)
        case "ruby":
            return Color(red: 0.82, green: 0.20, blue: 0.20)
        case "java":
            return Color(red: 0.70, green: 0.42, blue: 0.15)
        default:
            return Color(red: 0.46, green: 0.50, blue: 0.58)
        }
    }
}

// MARK: - GitHub 搜索区顶部横幅

struct GitHubSearchBanner: View {
    let repoCount: Int
    let totalCount: Int
    let isSearching: Bool
    let subscriptionCount: Int
    let onManageSubscriptions: () -> Void

    private var countText: String? {
        guard repoCount > 0 else { return nil }
        let total = max(totalCount, repoCount)
        if total > repoCount {
            return "\(repoCount) / \(githubCompactCount(total))"
        }
        return "\(total) 个仓库"
    }

    var body: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.white.opacity(0.12))
                    .frame(width: 38, height: 38)
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6)
                    )
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("GitHub 仓库")
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundColor(.white)

                    if let countText {
                        Text(countText)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.16))
                            .clipShape(Capsule())
                    }

                    if isSearching && repoCount > 0 {
                        ProgressView()
                            .scaleEffect(0.62)
                            .tint(.white)
                    }
                }

                Text("搜索仓库 · 识别 IPA 与 Gnoix 插件 · 收藏自动检查更新")
                    .font(.system(size: 10.8))
                    .foregroundColor(.white.opacity(0.68))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            Button(action: {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onManageSubscriptions()
            }) {
                VStack(spacing: 2.5) {
                    Image(systemName: subscriptionCount > 0 ? "bookmark.fill" : "bookmark")
                        .font(.system(size: 13, weight: .semibold))
                    Text(subscriptionCount > 0 ? "\(subscriptionCount)" : "订阅")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(width: 44, height: 44)
                .background(Color.white.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                )
            }
            .buttonStyle(GnoixPressButtonStyle())
            .accessibilityLabel(subscriptionCount > 0 ? "管理 GitHub 仓库订阅，共 \(subscriptionCount) 个" : "管理 GitHub 仓库订阅")
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 12)
        .background {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.20, green: 0.22, blue: 0.28),
                        Color(red: 0.11, green: 0.12, blue: 0.15)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [
                        Color(red: 0.42, green: 0.54, blue: 0.96).opacity(0.26),
                        .clear
                    ],
                    center: .topTrailing,
                    startRadius: 2,
                    endRadius: 170
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.6)
        )
    }
}

// MARK: - GitHub 仓库搜索卡片

struct GitHubRepoRowCard: View {
    let repo: GitHubRepoItem
    let isSubscribed: Bool
    let isUpdating: Bool
    let onTap: () -> Void
    let onToggleSubscribe: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onTap()
            }) {
                HStack(alignment: .top, spacing: 12) {
                    MarketAppIconView(url: repo.avatarURL, size: 52, cornerRadius: 14)

                    VStack(alignment: .leading, spacing: 4) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 5) {
                                Text(repo.name)
                                    .font(.system(size: 15.5, weight: .bold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .layoutPriority(1)

                                if repo.archived {
                                    Text("已归档")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundColor(.orange)
                                        .padding(.horizontal, 4.5)
                                        .padding(.vertical, 1)
                                        .background(Color.orange.opacity(0.12))
                                        .clipShape(Capsule())
                                        .fixedSize(horizontal: true, vertical: false)
                                }

                                Spacer(minLength: 0)
                            }

                            Text(repo.ownerLogin)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Text(repo.displayDescription)
                            .font(.system(size: 12.2))
                            .foregroundStyle(.secondary)
                            .lineSpacing(1.5)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        HStack(spacing: 9) {
                            HStack(spacing: 3) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 8.5))
                                    .foregroundStyle(.orange)
                                Text(repo.stargazersCount.formatted())
                                    .foregroundStyle(.secondary)
                            }

                            if let lang = repo.language, !lang.isEmpty {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(GitHubLanguageStyle.color(for: lang))
                                        .frame(width: 6.5, height: 6.5)
                                    Text(lang)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }

                            if let relative = repo.updatedRelativeText {
                                Text("更新于 \(relative)")
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .font(.system(size: 10.2, weight: .medium))
                    }

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(GnoixPressButtonStyle())

            Button(action: {
                UIImpactFeedbackGenerator(style: isSubscribed ? .light : .medium).impactOccurred()
                onToggleSubscribe()
            }) {
                Group {
                    if isUpdating {
                        ProgressView()
                            .scaleEffect(0.68)
                            .tint(isSubscribed ? Color.accentColor : Color.secondary)
                    } else {
                        Image(systemName: isSubscribed ? "bookmark.fill" : "bookmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isSubscribed ? Color.accentColor : Color.secondary)
                    }
                }
                .frame(width: 32, height: 32)
                .background(
                    Circle().fill(
                        isSubscribed
                            ? Color.accentColor.opacity(0.14)
                            : Color(UIColor.tertiarySystemFill).opacity(0.72)
                    )
                )
                .overlay(
                    Circle().strokeBorder(
                        isSubscribed ? Color.accentColor.opacity(0.24) : Color.clear,
                        lineWidth: 0.8
                    )
                )
            }
            .buttonStyle(GnoixPressButtonStyle())
            .disabled(isUpdating)
            .accessibilityLabel(isSubscribed ? "取消订阅 \(repo.fullName)" : "订阅 \(repo.fullName)")
        }
        .padding(13)
        .gnoixCard(radius: 16, tintWash: isSubscribed ? Color.accentColor : nil)
    }
}

// MARK: - GitHub 搜索骨架屏

struct GitHubRepoSearchSkeletonView: View {
    @State private var pulsing = false

    var body: some View {
        VStack(spacing: 12) {
            ForEach(0..<2, id: \.self) { _ in
                HStack(alignment: .top, spacing: 12) {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(GnoixDS.elevatedFill)
                        .frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 7) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(GnoixDS.elevatedFill)
                            .frame(width: 148, height: 11)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(GnoixDS.elevatedFill)
                            .frame(height: 9)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(GnoixDS.elevatedFill)
                            .frame(width: 112, height: 9)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(GnoixDS.elevatedFill)
                            .frame(width: 146, height: 8)
                    }
                    Circle()
                        .fill(GnoixDS.elevatedFill)
                        .frame(width: 32, height: 32)
                }
                .padding(13)
                .gnoixCard(radius: 16)
            }
        }
        .padding(.horizontal, 16)
        .opacity(pulsing ? 0.45 : 1.0)
        .animation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true), value: pulsing)
        .onAppear { pulsing = true }
    }
}

// MARK: - GitHub 搜索状态卡片

struct GitHubSearchStateCard: View {
    let icon: String
    let tint: Color
    let title: String
    let message: String
    var showProgress: Bool = false
    var retryTitle: String? = nil
    var onRetry: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 11) {
                ZStack {
                    Circle()
                        .fill(tint.opacity(0.12))
                        .frame(width: 36, height: 36)
                    if showProgress {
                        ProgressView()
                            .scaleEffect(0.78)
                            .tint(tint)
                    } else {
                        Image(systemName: icon)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(tint)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(message)
                        .font(.system(size: 11.8))
                        .foregroundColor(.secondary)
                        .lineSpacing(1.8)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }

            if let retryTitle, let onRetry {
                Button(action: onRetry) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                        Text(retryTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .buttonStyle(GnoixPressButtonStyle())
            }
        }
        .padding(14)
        .gnoixCard(radius: 16)
        .padding(.horizontal, 16)
    }
}

// MARK: - GitHub 仓库详情 Sheet（Release IPA 列表 + 订阅 + 安装）

struct GitHubRepoDetailSheet: View {
    let repo: GitHubRepoItem

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @ObservedObject private var subscriptions = GitHubRepoSubscriptionManager.shared
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    @ObservedObject private var pluginLoader = ModulePluginLoader.shared

    @State private var apps: [IPAMarketApp] = []
    @State private var isLoading: Bool = true
    @State private var errorMessage: String? = nil
    @State private var pendingInstallApp: IPAMarketApp? = nil
    @State private var showInstallTargetDialog: Bool = false

    private struct ReleaseGroup: Identifiable {
        let id: String
        let tagDisplay: String
        let dateText: String?
        let releaseURL: URL?
        let apps: [IPAMarketApp]
    }

    private var releaseGroups: [ReleaseGroup] {
        var order: [String] = []
        var map: [String: [IPAMarketApp]] = [:]
        for app in apps {
            let tag = app.githubReleaseTag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let key = tag.isEmpty ? "unknown" : tag
            if map[key] == nil { order.append(key) }
            map[key, default: []].append(app)
        }
        return order.map { key in
            let items = map[key] ?? []
            let first = items.first
            let tagDisplay: String = {
                guard key != "unknown" else { return "未标注版本" }
                return IPAMarketApp.formattedVersion(key) ?? key
            }()
            let dateText: String? = ((first?.updatedAt ?? 0) > 0) ? first?.formattedDate : nil
            let releaseURL: URL? = {
                guard let raw = first?.githubReleaseURLString, !raw.isEmpty else { return nil }
                return URL(string: raw)
            }()
            return ReleaseGroup(
                id: key,
                tagDisplay: tagDisplay,
                dateText: dateText,
                releaseURL: releaseURL,
                apps: items
            )
        }
    }

    private var isSubscribed: Bool {
        subscriptions.isSubscribed(repo)
    }

    private var isUpdatingSubscription: Bool {
        subscriptions.isUpdating(repo)
    }

    var body: some View {
        ZStack {
            NavigationStack {
                ScrollView {
                    VStack(spacing: 16) {
                        heroCard
                        releaseSection
                        Spacer(minLength: 24)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                }
                .gnoixAmbientBackground(tint: .cyan)
                .navigationTitle("仓库详情")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("完成") {
                            dismiss()
                        }
                    }
                }
                .task {
                    pluginLoader.refreshDiscoveredRecords()
                    await loadIPAs(forceRefresh: false)
                }
            }

            if showInstallTargetDialog, let app = pendingInstallApp {
                InstallTargetPickerModal(
                    title: app.title,
                    subtitle: "选择安装方式",
                    iconImage: nil,
                    iconURL: app.fullCoverURL,
                    appBundleID: app.bundleID,
                    onDismiss: {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            showInstallTargetDialog = false
                            pendingInstallApp = nil
                        }
                    },
                    onSelectTarget: { target in
                        let targetApp = pendingInstallApp
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            showInstallTargetDialog = false
                            pendingInstallApp = nil
                        }
                        if let targetApp {
                            IPAMarketDownloadManager.shared.startDownloadAndInstall(app: targetApp, destination: target)
                        }
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
                .zIndex(100)
            }
        }
    }

    // MARK: 仓库头部卡片

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 13) {
                MarketAppIconView(url: repo.avatarURL, size: 60, cornerRadius: 15)

                VStack(alignment: .leading, spacing: 4) {
                    (Text(repo.ownerLogin + "/")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(.secondary)
                     + Text(repo.name)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.primary))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 7) {
                        if let lang = repo.language, !lang.isEmpty {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(GitHubLanguageStyle.color(for: lang))
                                    .frame(width: 7, height: 7)
                                Text(lang)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(.secondary)
                            }
                        }
                        if repo.archived {
                            Text("已归档")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(.orange)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.12))
                                .clipShape(Capsule())
                        }
                    }

                    if let relative = repo.updatedRelativeText {
                        Text("最近更新于 \(relative)")
                            .font(.system(size: 10.8))
                            .foregroundColor(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }

            if let desc = repo.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                Text(desc)
                    .font(.system(size: 12.8))
                    .foregroundColor(.secondary)
                    .lineSpacing(2.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
                .opacity(0.65)

            HStack(spacing: 0) {
                statItem(
                    icon: "star.fill",
                    tint: .orange,
                    value: repo.stargazersCount.formatted(),
                    label: "Star"
                )
                Divider().frame(height: 26)
                statItem(
                    icon: "tray.and.arrow.down.fill",
                    tint: Color(red: 0.22, green: 0.56, blue: 0.96),
                    value: (repo.forksCount ?? 0).formatted(),
                    label: "Fork"
                )
                Divider().frame(height: 26)
                statItem(
                    icon: "shippingbox.fill",
                    tint: .accentColor,
                    value: isLoading ? "…" : "\(apps.count) 个",
                    label: "可安装包"
                )
            }

            HStack(spacing: 10) {
                Button {
                    guard !isUpdatingSubscription else { return }
                    let wasSubscribed = isSubscribed
                    UIImpactFeedbackGenerator(style: wasSubscribed ? .light : .medium).impactOccurred()
                    subscriptions.toggleSubscription(repo)
                    if wasSubscribed {
                        GnoixToastCenter.shared.showNotice("已取消订阅 \(repo.fullName)", title: "已取消订阅")
                    } else {
                        GnoixToastCenter.shared.showSuccess("已订阅 \(repo.fullName)，将自动检查最新 Release 更新", title: "订阅成功")
                    }
                } label: {
                    HStack(spacing: 5) {
                        if isUpdatingSubscription {
                            ProgressView()
                                .scaleEffect(0.68)
                                .tint(isSubscribed ? Color.accentColor : .white)
                        } else {
                            Image(systemName: isSubscribed ? "bookmark.fill" : "bookmark")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        Text(isSubscribed ? "已订阅" : "订阅更新")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundColor(isSubscribed ? Color.accentColor : .white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(isSubscribed ? Color.accentColor.opacity(0.12) : Color.accentColor)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(isSubscribed ? Color.accentColor.opacity(0.22) : Color.clear, lineWidth: 0.8)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(GnoixPressButtonStyle())
                .disabled(isUpdatingSubscription)

                if let url = URL(string: repo.htmlURL) {
                    Button {
                        openURL(url)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("GitHub")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background(GnoixDS.elevatedFill)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                }
            }
        }
        .padding(15)
        .gnoixCard(radius: 18, tintWash: isSubscribed ? Color.accentColor : nil)
    }

    private func statItem(icon: String, tint: Color, value: String, label: String) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tint)
                Text(value)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.primary)
            }
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Release 列表

    private var releaseSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Release 安装包")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.primary)
                        if !isLoading && errorMessage == nil {
                            Text("\(apps.count) 个资产")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Color.accentColor.opacity(0.12))
                                .clipShape(Capsule())
                        }
                    }
                    let hasPlugins = apps.contains { $0.isGnoixPluginAsset }
                    Text(hasPlugins ? "支持 IPA 应用与 Gnoix 插件，点「安装」直接获取" : "点「安装」后选择沙盒容器或自签至桌面")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
                Button {
                    Task {
                        await loadIPAs(forceRefresh: true)
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(GnoixDS.elevatedFill)
                            .frame(width: 32, height: 32)
                        if isLoading {
                            ProgressView()
                                .scaleEffect(0.64)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(.accentColor)
                        }
                    }
                }
                .buttonStyle(GnoixPressButtonStyle())
                .disabled(isLoading)
                .accessibilityLabel("刷新 Release IPA")
            }
            .padding(.horizontal, 2)

            if isLoading {
                GitHubReleaseSkeletonView()
            } else if let error = errorMessage {
                releaseErrorCard(error)
            } else if apps.isEmpty {
                releaseEmptyCard
            } else {
                ForEach(releaseGroups) { group in
                    releaseGroupCard(group)
                }
            }
        }
    }

    private func releaseGroupCard(_ group: ReleaseGroup) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "tag.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.accentColor)
                Text(group.tagDisplay)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.primary)
                if let date = group.dateText {
                    Text("•")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Text(date)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
                if let url = group.releaseURL {
                    Button {
                        openURL(url)
                    } label: {
                        HStack(spacing: 2) {
                            Text("Release")
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 8.5, weight: .bold))
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.accentColor.opacity(0.055))

            Divider()
                .opacity(0.65)

            ForEach(Array(group.apps.enumerated()), id: \.element.id) { index, app in
                GitHubAssetRow(
                    app: app,
                    installStatus: app.isGnoixPluginAsset
                        ? MarketAppInstallHelper.checkInstallStatus(for: app, installedPlugins: pluginLoader.records)
                        : .notInstalled,
                    onInstallClick: { tapped in
                        handleInstallTap(tapped)
                    }
                )
                if index < group.apps.count - 1 {
                    Divider()
                        .padding(.leading, 64)
                        .opacity(0.65)
                }
            }
        }
        .gnoixCard(radius: 16)
    }

    private func releaseErrorCard(_ message: String) -> some View {
        VStack(spacing: 11) {
            HStack(alignment: .top, spacing: 11) {
                ZStack {
                    Circle()
                        .fill(Color.orange.opacity(0.12))
                        .frame(width: 36, height: 36)
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(.orange)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("读取 Release 失败")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(message)
                        .font(.system(size: 11.8))
                        .foregroundColor(.secondary)
                        .lineSpacing(1.6)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            Button {
                Task {
                    await loadIPAs(forceRefresh: true)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                    Text("重新加载")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Color.accentColor)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
            .buttonStyle(GnoixPressButtonStyle())
        }
        .padding(14)
        .gnoixCard(radius: 16)
    }

    private var releaseEmptyCard: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.secondary.opacity(0.10))
                    .frame(width: 48, height: 48)
                Image(systemName: "shippingbox")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Text("该仓库的 Release 中没有找到 IPA 或 Gnoix 插件")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.primary)
                .multilineTextAlignment(.center)
            Text("可前往 GitHub Release 页面确认维护者是否提供 .ipa 或 .gnoixplugin 安装包。")
                .font(.system(size: 11.8))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(1.6)
            if let url = URL(string: "https://github.com/\(repo.fullName)/releases") {
                Button {
                    openURL(url)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "safari")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("打开 Release 页面")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(Color.accentColor.opacity(0.12))
                    .clipShape(Capsule())
                }
                .buttonStyle(GnoixPressButtonStyle())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .gnoixCard(radius: 16)
    }

    private func handleInstallTap(_ app: IPAMarketApp) {
        if app.isGnoixPluginAsset {
            IPAMarketDownloadManager.shared.startDownloadAndInstall(app: app, destination: .plugin)
            return
        }
        if autoSignManager.isAdHocDirectSignMode && autoSignManager.availableSigningRoutes.count <= 1 {
            IPAMarketDownloadManager.shared.startDownloadAndInstall(app: app, destination: .springboard)
        } else {
            pendingInstallApp = app
            withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                showInstallTargetDialog = true
            }
        }
    }

    @MainActor
    private func loadIPAs(forceRefresh: Bool) async {
        isLoading = true
        do {
            let loaded = try await GitHubReleaseSearchService.shared.fetchIPAs(for: repo, forceRefresh: forceRefresh)
            if Task.isCancelled { return }
            apps = loaded
            errorMessage = nil
            isLoading = false
        } catch is CancellationError {
            // 视图关闭或任务取消
        } catch {
            if Task.isCancelled { return }
            apps = []
            errorMessage = (error as? GitHubSearchError)?.userMessage ?? error.localizedDescription
            isLoading = false
        }
    }
}

// MARK: - Release 加载骨架

struct GitHubReleaseSkeletonView: View {
    @State private var pulsing = false

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<3, id: \.self) { index in
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(GnoixDS.elevatedFill)
                        .frame(width: 38, height: 38)
                    VStack(alignment: .leading, spacing: 6) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(GnoixDS.elevatedFill)
                            .frame(width: 158, height: 10)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(GnoixDS.elevatedFill)
                            .frame(width: 76, height: 8)
                    }
                    Spacer(minLength: 0)
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(GnoixDS.elevatedFill)
                        .frame(width: 64, height: 30)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 11)
                if index < 2 {
                    Divider()
                        .padding(.leading, 64)
                        .opacity(0.65)
                }
            }
        }
        .gnoixCard(radius: 16)
        .opacity(pulsing ? 0.45 : 1.0)
        .animation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true), value: pulsing)
        .onAppear { pulsing = true }
    }
}

// MARK: - Release 资产行

struct GitHubAssetRow: View {
    let app: IPAMarketApp
    var installStatus: MarketAppInstallStatus = .notInstalled
    let onInstallClick: (IPAMarketApp) -> Void

    @ObservedObject private var downloadManager = IPAMarketDownloadManager.shared

    var body: some View {
        let status = downloadManager.status(for: app.id)
        let isPlugin = app.isGnoixPluginAsset
        let pluginToken = (app.pluginAssetStem ?? app.title)
            .lowercased()
            .replacingOccurrences(of: "plugin", with: "")
            .trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        let pluginStyle = PluginVisualMeta.style(for: pluginToken)
        HStack(spacing: 12) {
            if isPlugin {
                GnoixSoftIconBadge(
                    icon: pluginStyle.symbol,
                    colors: pluginStyle.colors,
                    size: 38,
                    iconSize: 15,
                    cornerRadius: 10
                )
            } else {
                GnoixSoftIconBadge(
                    icon: "shippingbox.fill",
                    colors: [
                        Color(red: 0.25, green: 0.56, blue: 0.98),
                        Color(red: 0.16, green: 0.75, blue: 0.86)
                    ],
                    size: 38,
                    iconSize: 14.5,
                    cornerRadius: 10
                )
            }

            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 5) {
                    Text(app.githubAssetName ?? app.title)
                        .font(.system(size: 13.2, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                HStack(spacing: 5) {
                    Text(app.formattedSize)
                        .font(.system(size: 10.5, weight: .medium))
                    Text("•")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                    if isPlugin {
                        Text("Gnoix 插件")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.indigo)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.indigo.opacity(0.11), in: Capsule())
                        if case .updateAvailable(let oldVer, let newVer, _) = installStatus {
                            Text("v\(oldVer) → \(IPAMarketApp.formattedVersion(newVer) ?? newVer)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.orange)
                        }
                    } else {
                        Text("IPA 安装包")
                            .font(.system(size: 10.5))
                    }
                }
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)
            actionView(for: status, isPlugin: isPlugin)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10.5)
    }

    @ViewBuilder
    private func actionView(for status: MarketDownloadStatus, isPlugin: Bool) -> some View {
        switch status {
        case .idle:
            if isPlugin, case .updateAvailable = installStatus {
                Button {
                    onInstallClick(app)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10, weight: .bold))
                        Text("更新")
                            .font(.system(size: 12.5, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 30)
                    .background(Color.orange)
                    .clipShape(Capsule())
                }
                .buttonStyle(GnoixPressButtonStyle())
            } else if isPlugin, case .installed = installStatus {
                Button {
                    onInstallClick(app)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                        Text("已安装")
                            .font(.system(size: 11, weight: .bold))
                    }
                    .foregroundStyle(.green)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(Color.green.opacity(0.12))
                    .clipShape(Capsule())
                }
                .buttonStyle(GnoixPressButtonStyle())
            } else {
                Button {
                    onInstallClick(app)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("安装")
                            .font(.system(size: 12.5, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 30)
                    .background(isPlugin ? Color.indigo : Color.accentColor)
                    .clipShape(Capsule())
                }
                .buttonStyle(GnoixPressButtonStyle())
            }
        case .downloading(let progress, _, _, _):
            Button {
                downloadManager.pauseDownload(appId: app.id)
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.accentColor.opacity(0.15), lineWidth: 3)
                    Circle()
                        .trim(from: 0, to: CGFloat(max(0.05, progress)))
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 0.2), value: progress)
                    Text("\(Int(progress * 100))%")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button {
                    downloadManager.pauseDownload(appId: app.id)
                } label: {
                    Label("暂停下载", systemImage: "pause.circle")
                }
                Button(role: .destructive) {
                    downloadManager.cancelDownload(appId: app.id)
                } label: {
                    Label("取消下载", systemImage: "xmark.circle")
                }
            }
        case .paused:
            Button {
                downloadManager.resumeDownload(app: app)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 9, weight: .bold))
                    Text("继续")
                        .font(.system(size: 12, weight: .bold))
                }
                .foregroundStyle(.orange)
                .frame(width: 64, height: 30)
                .background(Color.orange.opacity(0.12))
                .clipShape(Capsule())
            }
            .buttonStyle(GnoixPressButtonStyle())
            .contextMenu {
                Button(role: .destructive) {
                    downloadManager.cancelDownload(appId: app.id)
                } label: {
                    Label("取消下载", systemImage: "xmark.circle")
                }
            }
        case .installing:
            HStack(spacing: 4) {
                ProgressView()
                    .scaleEffect(0.65)
                Text("安装中")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 64)
        case .installed:
            Button {
                onInstallClick(app)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                    Text("已安装")
                        .font(.system(size: 11, weight: .bold))
                }
                .foregroundStyle(.green)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Color.green.opacity(0.12))
                .clipShape(Capsule())
            }
            .buttonStyle(GnoixPressButtonStyle())
            .accessibilityLabel("已安装，点击可重新选择安装位置")
        case .failed:
            Button {
                onInstallClick(app)
            } label: {
                Text("重试")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(.red)
                    .frame(width: 64, height: 30)
                    .background(Color.red.opacity(0.12))
                    .clipShape(Capsule())
            }
            .buttonStyle(GnoixPressButtonStyle())
        }
    }
}

// MARK: - GitHub 仓库订阅管理 Sheet

struct GitHubSubscriptionsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var subscriptions = GitHubRepoSubscriptionManager.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    @ObservedObject private var pluginLoader = ModulePluginLoader.shared

    @State private var selectedRepo: GitHubRepoItem? = nil
    @State private var repoPendingUnsubscribe: GitHubRepoItem? = nil
    @State private var showingTokenSheet: Bool = false
    @State private var hasTokenSnapshot: Bool = GitHubTokenStore.hasToken

    private var updatableCount: Int {
        guard !subscriptions.subscribedApps.isEmpty else { return 0 }
        let snapshot = MarketAppInstallHelper.computeInstallStatusSnapshot(
            for: subscriptions.subscribedApps,
            containerApps: containerManager.installedApps,
            sideloadedApps: autoSignManager.sideloadedApps,
            installedPlugins: pluginLoader.records
        )
        return snapshot.updatableApps.count
    }

    private var isCheckingUpdates: Bool {
        !subscriptions.updatingRepoNames.isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    summaryCard

                    if subscriptions.subscriptions.isEmpty {
                        emptyStateCard
                    } else {
                        ForEach(subscriptions.subscriptions) { repo in
                            GitHubSubscriptionRowCard(
                                repo: repo,
                                subscriptions: subscriptions,
                                onOpen: {
                                    selectedRepo = repo
                                },
                                onRequestUnsubscribe: {
                                    repoPendingUnsubscribe = repo
                                }
                            )
                        }
                        Text("已启用 ETag 条件缓存（未发版返回 304，不消耗 GitHub 额度）。进入商店超过 30 分钟自动检查一次；点击「检查更新」可立即刷新全部仓库。")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                            .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 26)
            }
            .gnoixAmbientBackground(tint: .cyan)
            .navigationTitle("GitHub 订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showingTokenSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: hasTokenSnapshot ? "key.fill" : "key")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(hasTokenSnapshot ? .green : .secondary)
                            Text("Token")
                                .font(.system(size: 13, weight: .medium))
                        }
                    }
                    .accessibilityLabel("配置 GitHub 只读 Token")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .sheet(item: $selectedRepo) { repo in
                GitHubRepoDetailSheet(repo: repo)
            }
            .sheet(isPresented: $showingTokenSheet, onDismiss: {
                hasTokenSnapshot = GitHubTokenStore.hasToken
            }) {
                GitHubTokenConfigSheet()
            }
            .confirmationDialog(
                "取消订阅 \(repoPendingUnsubscribe?.fullName ?? "")？",
                isPresented: Binding(
                    get: { repoPendingUnsubscribe != nil },
                    set: { if !$0 { repoPendingUnsubscribe = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let repo = repoPendingUnsubscribe {
                    Button("取消订阅", role: .destructive) {
                        repoPendingUnsubscribe = nil
                        subscriptions.removeSubscription(repo)
                        GnoixToastCenter.shared.showNotice("已取消订阅 \(repo.fullName)", title: "已取消订阅")
                    }
                }
                Button("保留订阅", role: .cancel) {
                    repoPendingUnsubscribe = nil
                }
            } message: {
                Text("取消后将不再自动检查该仓库的 Release 更新。")
            }
        }
        .presentationDragIndicator(.visible)
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.20, green: 0.22, blue: 0.28),
                                    Color(red: 0.11, green: 0.12, blue: 0.15)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 44, height: 44)
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("已订阅 \(subscriptions.subscriptions.count) 个仓库")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.primary)
                    Text(lastCheckText)
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    Task {
                        await subscriptions.refreshAll(force: true)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isCheckingUpdates {
                            ProgressView()
                                .scaleEffect(0.66)
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        Text(isCheckingUpdates ? "检查中" : "检查更新")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(Color.accentColor)
                    .clipShape(Capsule())
                }
                .buttonStyle(GnoixPressButtonStyle())
                .disabled(subscriptions.subscriptions.isEmpty || isCheckingUpdates)
            }

            HStack(spacing: 0) {
                summaryStat(value: "\(subscriptions.subscriptions.count)", label: "订阅仓库", tint: .primary)
                Divider().frame(height: 26)
                summaryStat(value: "\(subscriptions.subscribedApps.count)", label: "可用包", tint: .primary)
                Divider().frame(height: 26)
                summaryStat(value: "\(updatableCount)", label: "可更新", tint: updatableCount > 0 ? .orange : .primary)
            }

            if let reset = subscriptions.rateLimitedUntil, reset > Date() {
                let mins = max(1, Int(ceil(reset.timeIntervalSinceNow / 60.0)))
                HStack(spacing: 6) {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.orange)
                    Text("已触发 GitHub 限流保护，约 \(mins) 分钟后恢复（配置只读 Token 可提升至 5000 次/时）")
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
            } else if let error = subscriptions.lastErrorMessage, !error.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(.orange)
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(14)
        .gnoixCard(radius: 18)
    }

    private var lastCheckText: String {
        if let progress = subscriptions.refreshProgress, progress.total > 0 {
            return "正在检查更新 (\(progress.completed)/\(progress.total))..."
        }
        if isCheckingUpdates {
            return "正在检查 Release 更新..."
        }
        if let date = subscriptions.lastRefreshDate {
            let seconds = Date().timeIntervalSince(date)
            if seconds < 60 { return "刚刚检查过更新" }
            if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前检查过更新" }
            if seconds < 86400 { return "\(Int(seconds / 3600)) 小时前检查过更新" }
            let f = DateFormatter()
            f.dateFormat = "MM-dd HH:mm"
            return "上次检查 \(f.string(from: date))"
        }
        return "尚未检查更新"
    }

    private func summaryStat(value: String, label: String, tint: Color) -> some View {
        VStack(spacing: 2.5) {
            Text(value)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(tint)
            Text(label)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var emptyStateCard: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.10))
                    .frame(width: 52, height: 52)
                Image(systemName: "bookmark")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundColor(.accentColor)
            }
            Text("还没有订阅 GitHub 仓库")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.primary)
            Text("在商店搜索框中搜索 GitHub 仓库，点击仓库卡片右侧的收藏按钮即可订阅；订阅后会自动检查最新 Release（支持 IPA 与 Gnoix 插件），并在安装后识别更新。")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .lineSpacing(2.2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 6)
            Button {
                dismiss()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text("返回商店搜索")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(Color.accentColor)
                .clipShape(Capsule())
            }
            .buttonStyle(GnoixPressButtonStyle())
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(22)
        .gnoixCard(radius: 18)
    }
}

private struct GitHubTokenConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var tokenInput: String = ""
    @State private var savedPreview: String? = GitHubTokenStore.maskedPreview()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let savedPreview {
                        HStack {
                            Label("当前已配置", systemImage: "checkmark.seal.fill")
                                .foregroundColor(.green)
                            Spacer()
                            Text(savedPreview)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                    SecureField("粘贴 GitHub Fine-grained / 只读 Token", text: $tokenInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("GitHub API Token（可选）")
                } footer: {
                    Text("未配置时匿名额度为 60 次/小时，配置只读 Token 后提升至 5000 次/小时。Token 保存在系统钥匙串，仅直连发送给 api.github.com，不会转发给任何第三方加速节点。")
                }

                Section {
                    Button {
                        let cleaned = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleaned.isEmpty else { return }
                        GitHubTokenStore.token = cleaned
                        savedPreview = GitHubTokenStore.maskedPreview()
                        tokenInput = ""
                        GnoixToastCenter.shared.showSuccess("已安全保存 GitHub Token", title: "保存成功")
                        dismiss()
                    } label: {
                        HStack {
                            Spacer()
                            Text("保存 Token")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if savedPreview != nil {
                        Button(role: .destructive) {
                            GitHubTokenStore.token = nil
                            savedPreview = nil
                            tokenInput = ""
                            GnoixToastCenter.shared.showNotice("已清除 GitHub Token", title: "已清除")
                        } label: {
                            HStack {
                                Spacer()
                                Text("清除已保存的 Token")
                                Spacer()
                            }
                        }
                    }
                }
            }
            .navigationTitle("GitHub Token")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}

private struct GitHubSubscriptionRowCard: View {
    let repo: GitHubRepoItem
    @ObservedObject var subscriptions: GitHubRepoSubscriptionManager
    let onOpen: () -> Void
    let onRequestUnsubscribe: () -> Void

    private var isUpdating: Bool {
        subscriptions.isUpdating(repo)
    }

    private var isMuted: Bool {
        subscriptions.isAutoCheckMuted(repo)
    }

    private var latestApps: [IPAMarketApp] {
        subscriptions.latestApps(for: repo)
    }

    private var errorMessage: String? {
        subscriptions.errorMessage(for: repo)
    }

    private var latestVersion: String? {
        latestApps.first?.displayVersion
    }

    private var assetCountText: String {
        let pluginCount = latestApps.filter { $0.isGnoixPluginAsset }.count
        let appCount = latestApps.count - pluginCount
        if pluginCount > 0 && appCount > 0 {
            return "\(appCount) 应用 · \(pluginCount) 插件"
        } else if pluginCount > 0 {
            return "\(pluginCount) 个插件"
        } else {
            return "\(appCount) 个 IPA"
        }
    }

    private var latestReleaseDateText: String? {
        guard let first = latestApps.first, (first.updatedAt ?? 0) > 0 else { return nil }
        return first.formattedDate
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onOpen()
            }) {
                HStack(alignment: .top, spacing: 12) {
                    MarketAppIconView(url: repo.avatarURL, size: 48, cornerRadius: 13)

                    VStack(alignment: .leading, spacing: 4) {
                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 5) {
                                Text(repo.name)
                                    .font(.system(size: 14.5, weight: .bold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if isMuted {
                                    Text("已暂停自动检查")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundColor(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(Color(UIColor.tertiarySystemFill), in: Capsule())
                                }
                            }
                            Text(repo.ownerLogin)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Text(repo.displayDescription)
                            .font(.system(size: 11.8))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        statusLine
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(GnoixPressButtonStyle())

            VStack(spacing: 6) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onRequestUnsubscribe()
                } label: {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.accentColor.opacity(0.14)))
                        .overlay(Circle().strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 0.8))
                }
                .buttonStyle(GnoixPressButtonStyle())
                .accessibilityLabel("取消订阅 \(repo.fullName)")

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    subscriptions.toggleAutoCheckMuted(repo)
                } label: {
                    Image(systemName: isMuted ? "bell.slash.fill" : "bell.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isMuted ? Color.secondary : Color.green)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(isMuted ? Color(UIColor.tertiarySystemFill) : Color.green.opacity(0.12)))
                }
                .buttonStyle(GnoixPressButtonStyle())
                .accessibilityLabel(isMuted ? "恢复自动检查 \(repo.fullName)" : "暂停自动检查 \(repo.fullName)")
            }
        }
        .padding(12)
        .gnoixCard(radius: 16, tintWash: Color.accentColor)
    }

    @ViewBuilder
    private var statusLine: some View {
        if isUpdating {
            HStack(spacing: 5) {
                ProgressView()
                    .scaleEffect(0.62)
                Text("正在检查最新 Release...")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.secondary)
            }
        } else if let errorMessage, !errorMessage.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.orange)
                Text(errorMessage)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        } else if latestApps.isEmpty {
            Text("暂未在 Release 中找到 IPA 或插件包")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(.secondary)
        } else {
            HStack(spacing: 6) {
                if let latestVersion {
                    Text(latestVersion)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(Color.accentColor.opacity(0.12))
                        .clipShape(Capsule())
                }
                Text(assetCountText)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.secondary)
                if let date = latestReleaseDateText ?? repo.updatedDateText {
                    Text("· \(date)")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}
