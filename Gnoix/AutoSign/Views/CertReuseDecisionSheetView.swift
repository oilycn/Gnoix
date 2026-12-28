import SwiftUI
import UniformTypeIdentifiers

/// Apple ID 云端证书名额已满 (7460) 决策弹窗（参考 BariStore）：
/// 不批量撤销任何证书，只列出云端活跃证书供用户选择一张撤销；同账号多设备推荐导入备份 .p12 共用。
struct CertReuseDecisionSheetView: View {
    @ObservedObject var manager = AutoSignManager.shared
    @ObservedObject var containerManager = GnoixContainerManager.shared

    @State private var cloudCerts: [CloudCertItem] = []
    @State private var isLoadingCerts: Bool = true
    @State private var loadError: String? = nil
    /// 参考 BariStore：只撤销用户明确选中的一张云端证书，绝不批量撤销
    @State private var selectedSerial: String? = nil

    // 重置云端旧证书（二次确认弹窗）
    @State private var showingRevokeConfirm: Bool = false
    @State private var isRevoking: Bool = false
    @State private var revokeError: String? = nil

    // 导入同账号备份 P12（折叠次级选项）
    @State private var showBackupImport: Bool = false
    @State private var selectedP12URL: URL? = nil
    @State private var selectedFileName: String = ""
    @State private var p12Password: String = ""
    @State private var importError: String? = nil

    private var activeCerts: [CloudCertItem] {
        let now = Date()
        return cloudCerts.filter { !$0.isRevoked && ($0.expirationDate ?? .distantFuture) > now }
    }

    private var displayCount: Int {
        if !activeCerts.isEmpty { return activeCerts.count }
        return manager.pendingCertReuseInfo?.count ?? 0
    }

    private var selectedCert: CloudCertItem? {
        activeCerts.first(where: { $0.serialNumber == selectedSerial })
    }

    private var selectedCertLooksLikeGnoix: Bool {
        guard let cert = selectedCert else { return false }
        return (cert.machineName ?? cert.name).lowercased().contains("gnoix")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerCard

                    if isLoadingCerts {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.85)
                            Text("正在查询 Apple ID 名下的云端证书...")
                                .font(.system(size: 12.5))
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 4)
                    } else if let loadError = loadError {
                        Text("无法读取云端证书详情：\(loadError)")
                            .font(.system(size: 12.5))
                            .foregroundColor(.orange)
                            .padding(.horizontal, 4)
                    } else if !activeCerts.isEmpty {
                        cloudCertList
                    }

                    revokeActionCard
                    backupImportAccordion
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("选择要撤销的云端证书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        manager.cancelCertReuseDecision()
                    }
                    .disabled(isRevoking)
                }
            }
            .confirmationDialog(
                "确认撤销所选证书？",
                isPresented: $showingRevokeConfirm,
                titleVisibility: .visible
            ) {
                if let cert = selectedCert {
                    Button("撤销「\(cert.name)」并继续签名", role: .destructive) {
                        performRevokeSelected()
                    }
                }
                Button("暂不撤销", role: .cancel) { }
            } message: {
                if let cert = selectedCert {
                    let tail = String(cert.serialNumber.suffix(6))
                    Text(selectedCertLooksLikeGnoix
                         ? "仅撤销「\(cert.name)」(…\(tail))。同名 Gnoix 证书可能属于另一台设备，撤销后那台设备的应用会失效；若为同账号多设备，建议改为导入备份证书。"
                         : "仅撤销「\(cert.name)」(…\(tail))，不会影响其它设备或工具的证书。撤销后由该证书签名的应用需重新签名或安装。")
                }
            }
            .onAppear {
                loadCloudCerts()
            }
        }
    }

    // MARK: - 头部说明

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 17))
                    .foregroundColor(.orange)
                Text("云端开发证书名额已满 (7460)")
                    .font(.system(size: 15.5, weight: .bold))
            }

            Text("当前 Apple ID 已有 \(max(1, displayCount)) 张活跃证书，但本机没有可匹配的证书私钥（可能来自其它设备或签名工具）。请选择一张不再使用的证书撤销，Gnoix 不会自动批量撤销其它证书。")
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let targetEmail = manager.pendingCertReuseAccountEmail, !targetEmail.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "person.circle")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    Text("目标账号：\(targetEmail)")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if let nearest = manager.pendingCertReuseInfo?.nearestExpiration {
                HStack(spacing: 6) {
                    Image(systemName: "calendar")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    Text("最近到期时间：\(nearest)")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(.primary)
                }
            }

            Text("若某张证书还在另一台设备上使用，请不要撤销：在另一台设备导出备份 .p12，再在下方导入即可共用。")
                .font(.system(size: 12))
                .foregroundColor(.teal)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    // MARK: - 精简云端证书列表

    private var cloudCertList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(activeCerts.enumerated()), id: \.offset) { index, cert in
                if index > 0 {
                    Divider().padding(.leading, 14)
                }
                let isSelected = selectedSerial == cert.serialNumber
                let sourceTitle = cert.displaySourceTitle
                let cleanMachine = cert.machineName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let isGnoixNamed = (cleanMachine ?? cert.name).lowercased().contains("gnoix")
                Button {
                    selectedSerial = isSelected ? nil : cert.serialNumber
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(isSelected ? .accentColor : Color(UIColor.tertiaryLabel))

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(sourceTitle)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .lineLimit(1)
                                if let cleanMachine, !cleanMachine.isEmpty {
                                    Text("来源: \(cleanMachine)")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundColor(isGnoixNamed ? .orange : .blue)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background((isGnoixNamed ? Color.orange : Color.blue).opacity(0.12), in: Capsule())
                                } else if isGnoixNamed {
                                    Text("同名 Gnoix")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundColor(.orange)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Color.orange.opacity(0.12), in: Capsule())
                                }
                            }
                            if !cert.relatedApps.isEmpty {
                                Text("关联应用：\(cert.relatedApps.joined(separator: "、"))")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(.orange)
                                    .lineLimit(2)
                            } else {
                                Text("本机未检测到关联应用（其它设备或历史工具）")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.green)
                                    .lineLimit(1)
                            }
                            if let exp = cert.expirationDate {
                                Text("到期日：\(Self.dateText(exp)) · 序列号尾号 \(String(cert.serialNumber.suffix(6)))")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        if isSelected {
                            Text("已选择")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.accentColor)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRevoking)
            }
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(selectedSerial == nil ? Color.clear : Color.accentColor.opacity(0.18), lineWidth: 1)
        )
        .cornerRadius(14)
    }

    // MARK: - 主操作：重置云端旧证书

    private var revokeActionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let revokeError = revokeError {
                Text(revokeError)
                    .font(.system(size: 12.5))
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if selectedSerial == nil {
                Text("请先在上方列表选择一张要撤销的证书")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                showingRevokeConfirm = true
            } label: {
                HStack {
                    Spacer()
                    if isRevoking {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(0.85)
                            .padding(.trailing, 4)
                    } else {
                        Image(systemName: "minus.circle")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    Text(isRevoking ? "正在撤销所选证书..." : "撤销所选证书并继续签名")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                }
                .foregroundColor(.white)
                .padding(.vertical, 13)
                .background(selectedSerial == nil ? Color.gray.opacity(0.45) : Color.accentColor)
                .cornerRadius(12)
            }
            .disabled(isRevoking || selectedSerial == nil)
        }
    }

    private func performRevokeSelected() {
        guard let cert = selectedCert else {
            revokeError = "请先选择一张要撤销的证书"
            return
        }
        isRevoking = true
        revokeError = nil
        let targetEmail = manager.pendingCertReuseAccountEmail?.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let scopedSnapshot: AutoSignManager.ScopedAppleAccountSnapshot? = await MainActor.run {
                if let targetEmail, !targetEmail.isEmpty,
                   targetEmail.caseInsensitiveCompare(manager.config.appleID) != .orderedSame {
                    return manager.beginScopedAppleAccount(email: targetEmail)
                }
                return nil
            }
            defer {
                if let scopedSnapshot {
                    Task { @MainActor in
                        manager.restoreScopedAccountSnapshot(scopedSnapshot)
                    }
                }
            }
            do {
                _ = try await AppleAuthService.shared.revokeSingleDevelopmentCertificate(
                    serialNumber: cert.serialNumber,
                    anisetteServerURL: manager.config.anisetteServerURL
                )
                await MainActor.run {
                    if let scopedSnapshot {
                        manager.restoreScopedAccountSnapshot(scopedSnapshot)
                    }
                    self.isRevoking = false
                    self.selectedSerial = nil
                    self.manager.statusMessage = "已撤销所选证书，正在继续原任务..."
                    self.manager.retryAfterCertReuseResolution()
                }
            } catch {
                await MainActor.run {
                    self.isRevoking = false
                    self.revokeError = "撤销失败：\(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - 折叠高阶入口：导入同一 Apple ID 备份证书

    private var backupImportAccordion: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showBackupImport.toggle()
                }
            } label: {
                HStack {
                    Text("导入同一 Apple ID 在另一台设备导出的证书备份 (.p12)")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.secondary)
                    Spacer()
                    Image(systemName: showBackupImport ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showBackupImport {
                VStack(alignment: .leading, spacing: 10) {
                    Text("参考 BariStore：多设备共用同一张证书无需撤销。请在另一台设备导出 .p12 备份后在此导入；仅限同一 Apple ID 的 7 天开发证书，请勿导入独立 P12 分发证书。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)

                    Button {
                        let p12Types = [
                            UTType.pkcs12,
                            UTType(filenameExtension: "p12"),
                            UTType(filenameExtension: "pfx")
                        ].compactMap { $0 }
                        DocumentPickerHelper.pickDocument(contentTypes: p12Types, asCopy: true) { url in
                            self.selectedP12URL = url
                            self.selectedFileName = url.lastPathComponent
                            self.importError = nil
                        }
                    } label: {
                        HStack {
                            Label(selectedFileName.isEmpty ? "选取 .p12 备份文件" : selectedFileName, systemImage: "doc.badge.gearshape")
                                .font(.system(size: 13.5))
                                .foregroundColor(selectedFileName.isEmpty ? .accentColor : .primary)
                                .lineLimit(1)
                            Spacer()
                            Text(selectedFileName.isEmpty ? "选取" : "更换")
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(UIColor.tertiarySystemGroupedBackground))
                        .cornerRadius(10)
                    }

                    SecureField("备份密码（未设密码可留空）", text: $p12Password)
                        .font(.system(size: 13.5))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(UIColor.tertiarySystemGroupedBackground))
                        .cornerRadius(10)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    if let importError = importError {
                        Text(importError)
                            .font(.system(size: 12.5))
                            .foregroundColor(.red)
                    }

                    Button {
                        performImport()
                    } label: {
                        HStack {
                            Spacer()
                            Text("导入备份并继续")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white)
                            Spacer()
                        }
                        .padding(.vertical, 11)
                        .background(selectedP12URL == nil ? Color.gray.opacity(0.45) : Color.teal)
                        .cornerRadius(10)
                    }
                    .disabled(selectedP12URL == nil || isRevoking)
                }
                .padding(.top, 4)
                .transition(.opacity)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    private func performImport() {
        guard let url = selectedP12URL else { return }
        let trimmedPass = p12Password.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetEmail = manager.pendingCertReuseAccountEmail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let scopedSnapshot: AutoSignManager.ScopedAppleAccountSnapshot? = {
            if let targetEmail, !targetEmail.isEmpty,
               targetEmail.caseInsensitiveCompare(manager.config.appleID) != .orderedSame {
                return manager.beginScopedAppleAccount(email: targetEmail)
            }
            return nil
        }()
        let res = containerManager.importP12Certificate(url: url, password: trimmedPass, asSharedCloudBackup: true)
        if let scopedSnapshot {
            manager.restoreScopedAccountSnapshot(scopedSnapshot)
        }
        if res.success {
            manager.retryAfterCertReuseResolution()
        } else {
            importError = res.message
        }
    }

    // MARK: - 数据加载

    private func loadCloudCerts() {
        isLoadingCerts = true
        loadError = nil
        let targetEmail = manager.pendingCertReuseAccountEmail?.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let scopedSnapshot: AutoSignManager.ScopedAppleAccountSnapshot? = await MainActor.run {
                if let targetEmail, !targetEmail.isEmpty,
                   targetEmail.caseInsensitiveCompare(manager.config.appleID) != .orderedSame {
                    return manager.beginScopedAppleAccount(email: targetEmail)
                }
                return nil
            }
            defer {
                if let scopedSnapshot {
                    Task { @MainActor in
                        manager.restoreScopedAccountSnapshot(scopedSnapshot)
                    }
                }
            }
            do {
                let teamID = manager.currentEffectiveTeamID
                async let certsTask = AppleAuthService.shared.fetchCloudCertificates(
                    anisetteServerURL: manager.config.anisetteServerURL
                )
                async let relatedTask = manager.resolveRelatedAppsByCertSHA1(forTeamID: teamID)
                var items = try await certsTask
                let relatedMap = await relatedTask
                for i in items.indices {
                    if let sha = items[i].sha1?.lowercased(), let apps = relatedMap[sha] {
                        items[i].relatedApps = apps
                    }
                }
                await MainActor.run {
                    self.cloudCerts = items
                    if let selected = self.selectedSerial,
                       !items.contains(where: { !$0.isRevoked && $0.serialNumber == selected }) {
                        self.selectedSerial = nil
                    }
                    self.isLoadingCerts = false
                }
            } catch {
                await MainActor.run {
                    self.loadError = error.localizedDescription
                    self.isLoadingCerts = false
                }
            }
        }
    }

    private static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}
