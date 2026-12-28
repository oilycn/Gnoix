//
//  HostIdentityMigrationView.swift
//  Gnoix
//
//  宿主 Bundle ID 规范化迁移引导
//
//  背景：用全能签/爱思之类工具直接安装时，宿主 Bundle ID 是包内的原始值
//  （例如 cn.oily.gnoix.yuan），而 Gnoix 自身的自签续期需要一个「规范且稳定」的
//  App ID 才能被云端长期复用：
//      主 ID   : cn.oily.gnoix.<teamID>
//      备用 ID : cn.oily.gnoix.<teamID>.bk1 / bk2 / bk3
//      插件 ID : <宿主ID>.gnoixprocess
//  否则每换一次安装方式/包名，就会在 Apple 开发者后台多注册一对 App ID，
//  很快吃掉免费账号每周 10 个的配额。
//
//  本页负责：说明差异 → 导出旧实例数据 → 引导用规范 ID 重签安装 → 新实例导入。
//

import SwiftUI
import GnoixPluginKit
import UIKit
import ZIPFoundation

// MARK: - 宿主身份解析

@MainActor
public enum GnoixHostIdentity {
    /// 当前进程真实运行的 Bundle ID
    public static var currentBundleID: String {
        Bundle.main.bundleIdentifier ?? ""
    }

    private static func isValidTeamID(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count == 10, t != "未知", t.lowercased() != "unknown" else { return false }
        return t.unicodeScalars.allSatisfy {
            ("A"..."Z").contains($0) || ("a"..."z").contains($0) || ("0"..."9").contains($0)
        }
    }

    /// 当前生效的开发者 Team ID（优先取已登录会话解析出的真实 10 位 Team ID，严格过滤“未知”占位符）
    public static var teamID: String {
        let candidates: [String] = [
            UserDefaults.standard.string(forKey: "gnoix_apple_team_id") ?? "",
            SecureStore.value(for: "gnoix_apple_team_id") ?? "",
            SecureStore.value(for: "wftv_apple_team_id") ?? "",
            AutoSignManager.shared.certInfo.teamID,
            SigningEngine.shared.getCurrentAppTeamIdentifier() ?? ""
        ]
        return candidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { isValidTeamID($0) } ?? ""
    }

    /// 规范主 ID（对齐 SideStore / iLoader / AppleAuthService：默认使用大写 Team ID，云端匹配与覆盖安装均大小写不敏感）
    public static var canonicalBundleID: String? {
        let team = teamID
        guard !team.isEmpty else { return nil }
        return "cn.oily.gnoix.\(team.uppercased())"
    }

    /// 规范插件 ID
    public static var canonicalExtensionID: String? {
        canonicalBundleID.map { "\($0).gnoixprocess" }
    }

    /// 判断当前运行宿主是否本身已经是「某个已保存多账号的规范宿主 ID」，
    /// 避免在切换活跃账号到第二个 Apple ID 时误弹「宿主标识规范化」提示。
    public static var isCurrentBundleCanonicalForSavedAccount: Bool {
        let current = currentBundleID.lowercased()
        if current == "cn.oily.gnoix" { return true }
        guard let hostTeam = SigningEngine.shared.getCurrentAppTeamIdentifier()?.trimmingCharacters(in: .whitespacesAndNewlines),
              isValidTeamID(hostTeam) else {
            return false
        }
        guard current.hasPrefix("cn.oily.gnoix.") && current.contains(hostTeam.lowercased()) else {
            return false
        }
        return AppleAccountStore.shared.record(forTeamID: hostTeam) != nil
    }

    /// 是否需要迁移（当前运行的 ID 与规范 ID 不一致）
    public static var needsMigration: Bool {
        if UserDefaults.standard.bool(forKey: "gnoix_dismiss_host_identity_migration") {
            return false
        }
        if isCurrentBundleCanonicalForSavedAccount {
            return false
        }
        guard let canonical = canonicalBundleID?.lowercased(), !currentBundleID.isEmpty else { return false }
        let current = currentBundleID.lowercased()
        
        // 1. 若当前运行 ID 与期望规范 ID 严格一致，无需迁移
        if current == canonical { return false }
        
        // 2. 若当前运行 ID 是官方发布纯净 ID (cn.oily.gnoix)，天然合规，无需报警
        if current == "cn.oily.gnoix" { return false }
        
        // 3. 若当前 ID 已以 cn.oily.gnoix 开头且包含当前 Team ID，说明已被正确签入，无需重复报警
        let cleanTeam = teamID.lowercased()
        if !cleanTeam.isEmpty && current.hasPrefix("cn.oily.gnoix") && current.contains(cleanTeam) {
            return false
        }
        
        return true
    }

    /// 判断是否因 Bundle ID 不规范将导致安装为全新应用（物理级判断，不受首页横幅 dismiss 标志影响）
    public static var isNonStandardIDForNewInstall: Bool {
        guard let canonical = canonicalBundleID?.lowercased(), !currentBundleID.isEmpty else { return false }
        let current = currentBundleID.lowercased()
        if current == canonical { return false }
        if current == "cn.oily.gnoix" { return false }
        let cleanTeam = teamID.lowercased()
        if !cleanTeam.isEmpty && current.hasPrefix("cn.oily.gnoix") && current.contains(cleanTeam) {
            return false
        }
        return true
    }

    /// 判断目标应用安装是否因 Bundle ID 不规范需要作为全新应用写入桌面
    public static func requiresNewAppInstall(targetAppName: String? = nil, targetBundleID: String? = nil) -> Bool {
        let isHost = IPAParserService.isHostApplication(
            bundleID: targetBundleID ?? currentBundleID,
            appName: targetAppName
        )
        if isHost {
            return isNonStandardIDForNewInstall
        }
        return false
    }

    /// 系统弹窗详细说明文本（严格提醒 3 个自签槽位限制与卸载指引）
    public static func alertMessageForNewAppInstall(targetBundleID: String? = nil) -> String {
        let targetID = targetBundleID ?? canonicalBundleID ?? "cn.oily.gnoix.<TeamID>"
        return """
        当前运行 ID（\(currentBundleID)）与规范 ID（\(targetID)）不同，iOS 会将其作为新应用安装，无法原地覆盖旧版。

        免费 Apple ID 最多同时激活 3 个桌面自签应用。若桌面已满 3 个（含当前旧版），请先备份重要数据并在桌面卸载一个自签应用，腾出名额后再继续安装。
        """
    }
}

// MARK: - 迁移引导页

public struct HostIdentityMigrationView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var isExporting = false
    @State private var exportedURL: URL?
    @State private var exportMessage: String?
    @State private var showExportNameAlert = false
    @State private var exportFileNameInput = ""
    @State private var showShareSheet = false
    @State private var pendingBackupURL: URL?
    @State private var isImporting = false
    @State private var importMessage: String?
    @State private var isInstalling = false
    @State private var installMessage: String?
    @State private var showInstallConfirm = false

    public init() {}

    private var currentID: String { GnoixHostIdentity.currentBundleID }
    private var canonicalID: String { GnoixHostIdentity.canonicalBundleID ?? "（请先登录 Apple ID 以解析 Team ID）" }
    private var extensionID: String { GnoixHostIdentity.canonicalExtensionID ?? "—" }

    public var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    identityCard
                    reasonCard
                    impactCard
                    stepsCard
                    installSection
                    backupSection
                    importSection
                }
                .padding(20)
            }
            .background(Color(UIColor.systemGroupedBackground))
            .navigationTitle("宿主标识规范化")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("不再提示") {
                        UserDefaults.standard.set(true, forKey: "gnoix_dismiss_host_identity_migration")
                        dismiss()
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("稍后") { dismiss() }
                        .font(.footnote)
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear {
            pendingBackupURL = HostMigrationService.shared.pendingBackup()
        }
        .sheet(isPresented: $showShareSheet) {
            if let exportedURL {
                ActivityView(activityItems: [exportedURL])
            }
        }
        .alert("导出旧实例数据备份", isPresented: $showExportNameAlert) {
            TextField("备份文件名", text: $exportFileNameInput)
            Button("取消", role: .cancel) {}
            Button("打包并选择保存位置") {
                exportBackup(customName: exportFileNameInput)
            }
        } message: {
            Text("可自定义备份名称。打包完成后，将打开系统文件管理器供您选择保存路径（如 iCloud、我的 iPhone 或其他目录）。")
        }
    }

    // MARK: 各区块

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("让 Gnoix 用一个固定的 App ID 续签")
                .font(.title3.weight(.bold))
            Text("固定 ID 后，云端 App ID 只需注册一次就能长期复用，不再反复占用免费账号每周 10 个的配额。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var identityCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            idRow(title: "当前运行 ID", value: currentID, tint: .orange)
            Divider()
            idRow(title: "规范宿主 ID", value: canonicalID, tint: .green)
            Divider()
            idRow(title: "规范插件 ID", value: extensionID, tint: .blue)
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func idRow(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(tint)
                .textSelection(.enabled)
        }
    }

    private var reasonCard: some View {
        infoCard(
            icon: "questionmark.circle.fill",
            tint: .blue,
            title: "为什么要换",
            lines: [
                "全能签 / 爱思这类工具用包内原始 Bundle ID 安装，和你登录的 Apple ID 所属 Team 往往对不上；",
                "Gnoix 要续签就得按「Team 专属 ID」注册 App ID，一直换包名就会一直新建；",
                "固定成 \(canonicalID) 后，主机与插件各只需 1 个 App ID，一次注册、长期复用。"
            ]
        )
    }

    private var impactCard: some View {
        infoCard(
            icon: "exclamationmark.triangle.fill",
            tint: .orange,
            title: "会发生什么",
            lines: [
                "安装后桌面上会多出一个「新 Gnoix」实例，两个 App 相互独立；",
                "旧实例的沙盒应用、证书、配置不会自动带过去，需要先导出备份、装好后导入；",
                "确认新实例一切正常后，再删除旧实例即可。"
            ]
        )
    }

    private var stepsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("迁移三步")
                .font(.footnote.weight(.semibold))
            stepRow(index: 1, text: "导出旧实例数据备份（下方按钮，存到「文件」App 或隔空投送）")
            stepRow(index: 2, text: "点击下方「开始迁移」按钮 → 用规范 ID 重签并安装新实例")
            stepRow(index: 3, text: "打开新实例，导入刚才的备份，核对沙盒应用与证书后删除旧实例")
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func stepRow(index: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(index)")
                .font(.caption2.weight(.bold))
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.accentColor.opacity(0.15)))
                .foregroundStyle(Color.accentColor)
            Text(text)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private var backupSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                promptExportBackup()
            } label: {
                HStack {
                    Image(systemName: isExporting ? "clock.arrow.circlepath" : "square.and.arrow.up.on.square")
                    Text(isExporting ? "正在打包…" : "导出旧实例数据备份")
                    Spacer()
                }
                .font(.footnote.weight(.semibold))
                .padding(.vertical, 12)
                .padding(.horizontal, 14)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            }
            .disabled(isExporting)

            if let exportMessage {
                Text(exportMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text("备份包含：Applications（沙盒应用）、Data（应用数据）、Tweaks、LiveContainer 数据目录。不含 Apple ID 会话与配对凭证（请在新实例里重新登录）。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private var installSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                showInstallConfirm = true
            } label: {
                HStack {
                    Image(systemName: isInstalling ? "arrow.triangle.2.circlepath" : "arrow.down.app.fill")
                    Text(isInstalling ? "正在重签打包并安装…" : "开始迁移：用规范 ID 重签并安装新实例")
                    Spacer()
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.vertical, 13)
                .padding(.horizontal, 14)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12))
            }
            .disabled(isInstalling)

            if let installMessage {
                Text(installMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("会调用现有自签引擎：打包当前运行版本 → 向 Apple 申请规范 ID 的描述文件 → ZSign 重签 → 安装到桌面。安装完成后请从桌面打开新的 Gnoix 图标。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
        .alert("将安装一个新的 Gnoix 实例", isPresented: $showInstallConfirm) {
            Button("确认继续安装", role: .destructive) { startMigrationInstall() }
            Button("暂不安装，先去清理桌面", role: .cancel) {}
        } message: {
            Text(GnoixHostIdentity.alertMessageForNewAppInstall(targetBundleID: canonicalID))
        }
    }

    private func startMigrationInstall() {
        guard !isInstalling else { return }
        isInstalling = true
        installMessage = "正在准备…"
        Task { @MainActor in
            let result = await AutoSignManager.shared.clonePersonalSignedHostApp()
            isInstalling = false
            installMessage = result.message
        }
    }

    @ViewBuilder
    private var importSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "tray.and.arrow.down.fill").foregroundStyle(.green)
                Text("导入旧实例数据").font(.footnote.weight(.semibold))
            }
            Text("优先自动读取 App Group 里的备份；若旧实例用的是别的 Bundle ID / 组，请手动选择之前导出的 .zip。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                pickBackupFile()
            } label: {
                HStack {
                    Image(systemName: "folder.badge.plus")
                    Text("从文件选择备份 (.zip)")
                    Spacer()
                }
                .font(.footnote.weight(.semibold))
                .padding(.vertical, 12)
                .padding(.horizontal, 14)
                .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            }
            .disabled(isImporting)

            if let importMessage {
                Text(importMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))

        if let backup = pendingBackupURL {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "tray.and.arrow.down.fill").foregroundStyle(.green)
                    Text("检测到可导入的迁移备份").font(.footnote.weight(.semibold))
                    Spacer()
                    Button("忽略") {
                        HostMigrationService.shared.dismissBackup(at: backup)
                        pendingBackupURL = HostMigrationService.shared.pendingBackup()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .disabled(isImporting)
                }
                Text(backup.lastPathComponent)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button {
                    performImport(backup)
                } label: {
                    HStack {
                        Image(systemName: isImporting ? "clock.arrow.circlepath" : "arrow.down.doc.fill")
                        Text(isImporting ? "正在导入…" : "把备份导入到当前实例")
                        Spacer()
                    }
                    .font(.footnote.weight(.semibold))
                    .padding(.vertical, 12)
                    .padding(.horizontal, 14)
                    .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                }
                .disabled(isImporting)
                Text("已存在的同名目录不会被覆盖，只补齐缺失的应用与数据。导入完成后建议重启一次 Gnoix。")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(Color(UIColor.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func pickBackupFile() {
        DocumentPickerHelper.pickDocument(contentTypes: [.zip], asCopy: true) { url in
            let access = url.startAccessingSecurityScopedResource()
            let staged = (try? DocumentPickerHelper.stageFileToSandboxSafely(from: url, subdirectory: "PickedFiles")) ?? url
            if access { url.stopAccessingSecurityScopedResource() }
            pendingBackupURL = staged
            performImport(staged)
        } onCancel: {}
    }

    private func performImport(_ url: URL) {
        guard !isImporting else { return }
        isImporting = true
        importMessage = nil
        Task.detached(priority: .userInitiated) {
            do {
                let result = try HostMigrationService.shared.importBackup(at: url)
                await MainActor.run {
                    isImporting = false
                    importMessage = "✅ 已恢复 \(result.restored) 项，跳过 \(result.skipped) 项"
                    pendingBackupURL = nil
                }
            } catch {
                await MainActor.run {
                    isImporting = false
                    importMessage = "导入失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func infoCard(icon: String, tint: Color, title: String, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(tint)
                Text(title).font(.footnote.weight(.semibold))
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: 6) {
                    Text("·").foregroundStyle(.secondary)
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(UIColor.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: 备份

    private func promptExportBackup() {
        guard !isExporting else { return }
        exportFileNameInput = HostMigrationService.shared.generateDefaultBackupFileName()
        showExportNameAlert = true
    }

    private func exportBackup(customName: String) {
        guard !isExporting else { return }
        isExporting = true
        exportMessage = "正在打包…"
        Task.detached(priority: .userInitiated) {
            do {
                let url = try HostMigrationService.shared.exportBackup(customFileName: customName)
                await MainActor.run {
                    self.exportedURL = url
                    self.exportMessage = "打包完成，请选择保存位置…"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        DocumentPickerHelper.exportDocuments(urls: [url], asCopy: true) { success in
                            self.isExporting = false
                            if success {
                                self.exportMessage = "✅ 备份已成功导出至所选路径"
                            } else {
                                self.exportMessage = "已取消选择保存路径（App Group 中已保留副本）"
                            }
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    self.exportMessage = error.localizedDescription
                }
            }
        }
    }

}
