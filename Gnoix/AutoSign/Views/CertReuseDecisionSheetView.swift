import SwiftUI
import UniformTypeIdentifiers

/// Apple ID 云端证书重置决策弹窗：
/// 当云端已有活跃的 7 天开发证书、但本机没有任何匹配的 P12 私钥副本时弹出。
/// 以通俗文案引导用户「重置云端旧证书并自动继续签名」，并将「导入同账号备份 P12」折叠为高级选项。
struct CertReuseDecisionSheetView: View {
    @ObservedObject var manager = AutoSignManager.shared
    @ObservedObject var containerManager = GnoixContainerManager.shared

    @State private var cloudCerts: [CloudCertItem] = []
    @State private var isLoadingCerts: Bool = true
    @State private var loadError: String? = nil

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
        manager.pendingCertReuseInfo?.count ?? activeCerts.count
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
            .navigationTitle("重置 Apple ID 签名证书")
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
                "确认重置云端旧证书？",
                isPresented: $showingRevokeConfirm,
                titleVisibility: .visible
            ) {
                Button("确认重置并继续签名", role: .destructive) {
                    performRevokeAll()
                }
                Button("暂不重置", role: .cancel) { }
            } message: {
                Text("将撤销该 Apple ID 云端现有的 7 天开发证书并立即重新生成一张。此前用旧证书签名的应用之后重新续签一次即可，不影响已导入的独立 P12 证书与本地应用数据。")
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
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.system(size: 19))
                    .foregroundColor(.orange)
                Text("Apple ID 云端已有旧签名证书")
                    .font(.system(size: 15.5, weight: .bold))
            }

            Text("这个 Apple ID 之前在其他设备或签名工具生成过 \(max(1, displayCount)) 张 7 天开发证书，当前手机里没有保存它，所以无法直接继续签名。重置后 Gnoix 会重新生成一份新证书并自动继续刚才的操作。")
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let nearest = manager.pendingCertReuseInfo?.nearestExpiration {
                HStack(spacing: 6) {
                    Image(systemName: "calendar")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    Text("现有证书到期时间：\(nearest)")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(.primary)
                }
            }

            Text("仅重置该 Apple ID 的 7 天开发证书，不影响已导入的独立 P12 证书与已安装应用数据。")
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
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cert.name)
                            .font(.system(size: 13.5, weight: .medium))
                            .lineLimit(1)
                        if let exp = cert.expirationDate {
                            Text("到期日：\(Self.dateText(exp))")
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    Text("云端有效")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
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
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    Text(isRevoking ? "正在重置证书..." : "重置旧证书并继续签名")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                }
                .foregroundColor(.white)
                .padding(.vertical, 13)
                .background(Color.accentColor)
                .cornerRadius(12)
            }
            .disabled(isRevoking)
        }
    }

    private func performRevokeAll() {
        isRevoking = true
        revokeError = nil
        Task {
            do {
                let latest = try await AppleAuthService.shared.fetchCloudCertificates(
                    anisetteServerURL: manager.config.anisetteServerURL
                )
                let now = Date()
                let targets = latest.filter { !$0.isRevoked && ($0.expirationDate ?? .distantFuture) > now }
                var failures: [String] = []
                for cert in targets {
                    do {
                        _ = try await AppleAuthService.shared.revokeSingleDevelopmentCertificate(
                            serialNumber: cert.serialNumber,
                            anisetteServerURL: manager.config.anisetteServerURL
                        )
                    } catch {
                        failures.append("\(cert.name)：\(error.localizedDescription)")
                    }
                }
                await MainActor.run {
                    self.isRevoking = false
                    if failures.isEmpty {
                        self.manager.retryAfterCertReuseResolution()
                    } else {
                        self.revokeError = "部分证书重置失败：\n" + failures.joined(separator: "\n")
                        self.loadCloudCerts()
                    }
                }
            } catch {
                await MainActor.run {
                    self.isRevoking = false
                    self.revokeError = "获取云端证书失败：\(error.localizedDescription)"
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
                    Text("我曾导出过该 Apple ID 证书的备份 (.p12)")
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
                    Text("仅限同一 Apple ID 导出的 7 天开发证书备份，请勿在此导入独立的 P12 分发证书。")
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
        let res = containerManager.importP12Certificate(url: url, password: trimmedPass)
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
        Task {
            do {
                let items = try await AppleAuthService.shared.fetchCloudCertificates(
                    anisetteServerURL: manager.config.anisetteServerURL
                )
                await MainActor.run {
                    self.cloudCerts = items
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
