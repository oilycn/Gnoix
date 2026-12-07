import SwiftUI
import UniformTypeIdentifiers

/// 云端证书复用决策页（证书专题第 2 步）
/// 触发条件：签名 / 续签 / 安装被云端预检拦截——选定 Team 下已有活跃开发证书，但本机没有任何一份
/// P12 副本能与之匹配（私钥不在本机），系统已停止自动申请新证书以免浪费额度。
/// 三个出口：
/// ① 导入备份 P12：复用容器侧 importP12Certificate（选文件 + 密码的模式与 JITLessP12ImportSheetView 一致），成功后自动重试原操作；
/// ② 吊销云端旧证书：逐张 revokeSingle 吊销选定 Team 下的活跃证书，成功后自动重试原操作；
/// ③ 取消：关闭本页并给出状态文案，不重试。
/// 呈现纪律：禁止手势下滑关闭（同 TeamPicker 先例），只能经三个出口离开，避免决策被绕过后操作悬空。
struct CertReuseDecisionSheetView: View {
    @ObservedObject var manager = AutoSignManager.shared
    @ObservedObject var containerManager = GnoixContainerManager.shared

    @State private var cloudCerts: [CloudCertItem] = []
    @State private var isLoadingCerts: Bool = true
    @State private var loadError: String? = nil

    // 导入备份 P12
    @State private var selectedP12URL: URL? = nil
    @State private var selectedFileName: String = ""
    @State private var p12Password: String = ""
    @State private var importError: String? = nil

    // 吊销云端旧证书
    @State private var revokeArmed: Bool = false
    @State private var isRevoking: Bool = false
    @State private var revokeError: String? = nil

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
                            Text("正在拉取云端证书列表...")
                                .font(.system(size: 12.5))
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 4)
                    } else if let loadError = loadError {
                        Text("云端证书列表拉取失败：\(loadError)")
                            .font(.system(size: 12.5))
                            .foregroundColor(.orange)
                            .padding(.horizontal, 4)
                    } else if !activeCerts.isEmpty {
                        cloudCertList
                    }
                    importCard
                    revokeCard
                    cancelButton
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("证书需要处理")
            .navigationBarTitleDisplayMode(.inline)
            // 禁止手势下滑关闭：必须经三个出口明确结束决策，绕过收起会让被拦截的操作失去交代
            .interactiveDismissDisabled(true)
            .onAppear {
                loadCloudCerts()
            }
        }
    }

    // MARK: - 头部说明与拦截信息

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 18))
                    .foregroundColor(.orange)
                Text("云端已有证书，但本机缺少对应的私钥")
                    .font(.system(size: 15, weight: .bold))
            }
            Text("当前签名 Team 下已有 \(displayCount) 张活跃开发证书，但本机保存的证书副本都与它们对不上（私钥不在本机）。苹果的证书一旦签发，私钥无法从云端取回，所以系统已停止自动申请新证书——继续申请只会白白浪费证书额度（免费账号还会撞上 7460 上限）。")
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
            if let nearest = manager.pendingCertReuseInfo?.nearestExpiration {
                Text("云端最近一张证书到期日：\(nearest)")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.primary)
            }
            Text("请选择处理方式：导入那张证书的备份 P12（私钥在备份里），或吊销云端旧证书后重新申请。处理完成后将自动重试刚才的操作。")
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    private var cloudCertList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(activeCerts.enumerated()), id: \.offset) { index, cert in
                if index > 0 {
                    Divider().padding(.leading, 14)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(cert.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    Text("序列号 \(cert.serialNumber)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    if let exp = cert.expirationDate {
                        Text("到期日 \(Self.dateText(exp))")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    // MARK: - 出口一：导入备份 P12

    private var importCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("导入备份 P12")
                .font(.system(size: 14, weight: .bold))
            Text("如果你曾导出过这张证书的 .p12 备份（例如从 SideStore / 其它设备导出），导入后即可直接复用，无需吊销任何证书。")
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)

            Button {
                let p12Type = UTType(filenameExtension: "p12") ?? .data
                DocumentPickerHelper.pickDocument(contentTypes: [p12Type, .data]) { url in
                    self.selectedP12URL = url
                    self.selectedFileName = url.lastPathComponent
                    self.importError = nil
                }
            } label: {
                HStack {
                    Label(selectedFileName.isEmpty ? "选取 .p12 证书文件" : selectedFileName, systemImage: "doc.badge.gearshape")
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

            SecureField("证书密码 (导出时未设密码可留空)", text: $p12Password)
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
                    Text("导入并重试")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(.white)
                    Spacer()
                }
                .padding(.vertical, 12)
                .background(selectedP12URL == nil ? Color.gray.opacity(0.5) : Color.accentColor)
                .cornerRadius(12)
            }
            .disabled(selectedP12URL == nil)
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
            // 导入成功：新证书已落主存储，收起决策页并自动重试原操作一次
            manager.retryAfterCertReuseResolution()
        } else {
            importError = res.message
        }
    }

    // MARK: - 出口二：吊销云端旧证书并重试

    private var revokeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("吊销云端旧证书并重新申请")
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.red)
            Text("⚠️ 吊销后，用这些证书签名的所有应用将立即无法打开，直到用新证书重新签名安装。如果那些应用还在其它设备上使用，请优先选上面的导入备份。")
                .font(.system(size: 12.5))
                .foregroundColor(.red.opacity(0.85))

            if let revokeError = revokeError {
                Text(revokeError)
                    .font(.system(size: 12.5))
                    .foregroundColor(.red)
            }

            Button {
                if revokeArmed {
                    performRevokeAll()
                } else {
                    revokeArmed = true
                }
            } label: {
                HStack {
                    Spacer()
                    if isRevoking {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(0.85)
                            .padding(.trailing, 4)
                    }
                    Text(isRevoking ? "正在吊销..." : (revokeArmed ? "再次点按确认吊销并重试" : "吊销云端旧证书并重试"))
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(.white)
                    Spacer()
                }
                .padding(.vertical, 12)
                .background(Color.red.opacity(revokeArmed ? 1.0 : 0.75))
                .cornerRadius(12)
            }
            .disabled(isRevoking)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.06))
        .cornerRadius(14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.red.opacity(0.25), lineWidth: 0.8)
        )
    }

    private func performRevokeAll() {
        isRevoking = true
        revokeError = nil
        Task {
            do {
                // 以吊销当刻的云端列表为准（与预检同一来源），逐张吊销选定 Team 下的活跃证书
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
                        failures.append("\(cert.serialNumber)：\(error.localizedDescription)")
                    }
                }
                await MainActor.run {
                    self.isRevoking = false
                    if failures.isEmpty {
                        // 全部吊销成功：云端已腾空，收起决策页并自动重试原操作一次（重试将正常申请新证书）
                        self.manager.retryAfterCertReuseResolution()
                    } else {
                        self.revokeArmed = false
                        self.revokeError = "以下证书吊销失败，未执行重试：\n" + failures.joined(separator: "\n")
                        self.loadCloudCerts()
                    }
                }
            } catch {
                await MainActor.run {
                    self.isRevoking = false
                    self.revokeArmed = false
                    self.revokeError = "拉取云端证书列表失败：\(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - 出口三：取消

    private var cancelButton: some View {
        Button {
            manager.cancelCertReuseDecision()
        } label: {
            HStack {
                Spacer()
                Text("取消本次操作")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.vertical, 12)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(12)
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
