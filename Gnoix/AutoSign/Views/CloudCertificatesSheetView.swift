import SwiftUI
import UIKit

/// 苹果开发者后台云端证书列表全息查看面板
public struct CloudCertificatesSheetView: View {
    @ObservedObject var manager = AutoSignManager.shared
    @Environment(\.presentationMode) var presentationMode
    
    @State private var isLoading: Bool = true
    @State private var certificates: [CloudCertItem] = []
    @State private var errorMessage: String? = nil
    @State private var copiedSHA1: String? = nil
    @State private var revokingSerial: String? = nil
    @State private var pendingRevokeCert: CloudCertItem? = nil
    @State private var revokeToast: String? = nil
    @State private var hasRevokedAny: Bool = false

    private var is7460DecisionMode: Bool {
        manager.cloudCert7460PromptMessage != nil
    }
    
    public init() {}
    
    private var activeCount: Int {
        certificates.filter { !$0.isRevoked }.count
    }
    
    private var revokedCount: Int {
        certificates.filter { $0.isRevoked }.count
    }

    /// 当前本机正在使用的证书 SHA1（按当前账号/Team 取对应指纹，避免多账号下误标宿主证书）
    private var localCertificateSHA1: String? {
        let sha = manager.effectiveSigningCertSHA1(forEmail: manager.config.appleID, teamID: manager.currentEffectiveTeamID)
        return sha.isEmpty ? nil : sha.lowercased()
    }

    private func isCurrentLocalCertificate(_ cert: CloudCertItem) -> Bool {
        guard let local = localCertificateSHA1, let sha1 = cert.sha1?.lowercased() else { return false }
        return local == sha1
    }
    
    public var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: 16) {
                        ProgressView()
                            .scaleEffect(1.2)
                            .tint(.purple)
                        Text("正在从苹果开发者中心拉取云端证书...")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error = errorMessage {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 42))
                            .foregroundColor(.orange)
                        Text("拉取证书列表失败")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.primary)
                        Text(error)
                            .font(.system(size: 12.5))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Button {
                            loadCertificates()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.clockwise")
                                Text("重新加载")
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(Color.purple)
                            .clipShape(Capsule())
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 16) {
                            // 0. 7460 配额上限触发时的交互式决策提示横幅
                            if let promptMsg = manager.cloudCert7460PromptMessage {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: "exclamationmark.shield.fill")
                                        .font(.system(size: 18))
                                        .foregroundColor(.orange)
                                        .padding(.top, 1)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("云端开发证书已达上限 (7460)")
                                            .font(.system(size: 13.5, weight: .bold))
                                            .foregroundColor(.primary)
                                        Text(promptMsg)
                                            .font(.system(size: 12))
                                            .foregroundColor(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.orange.opacity(0.10))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(Color.orange.opacity(0.35), lineWidth: 0.8)
                                )
                                .cornerRadius(12)
                            }

                            // 1. 顶部统计面板
                            summaryHeaderView
                            
                            // 2. 证书清单列表
                            if certificates.isEmpty {
                                VStack(spacing: 10) {
                                    Image(systemName: "tray")
                                        .font(.system(size: 38))
                                        .foregroundColor(.secondary.opacity(0.5))
                                    Text("云端账户下暂未查到任何证书记录")
                                        .font(.system(size: 13.5))
                                        .foregroundColor(.secondary)
                                }
                                .padding(.vertical, 40)
                            } else {
                                VStack(spacing: 12) {
                                    ForEach(certificates) { cert in
                                        certificateCard(cert)
                                    }
                                }
                            }
                            
                            // 3. 机制科普说明
                            explanationFooterView
                        }
                        .padding(16)
                    }
                }
            }
            .navigationTitle("云端开发证书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        loadCertificates()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isLoading)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(is7460DecisionMode && !hasRevokedAny ? "暂不撤销" : "完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
        .onAppear {
            loadCertificates()
        }
        .onDisappear {
            manager.cloudCert7460PromptMessage = nil
        }
        .alert("确认撤销该云端证书？", isPresented: Binding(
            get: { pendingRevokeCert != nil },
            set: { if !$0 { pendingRevokeCert = nil } }
        ), presenting: pendingRevokeCert) { cert in
            Button("撤销此证书", role: .destructive) {
                revokeSingleCert(cert)
            }
            Button("取消", role: .cancel) {
                pendingRevokeCert = nil
            }
        } message: { cert in
            let nameTail = String(cert.serialNumber.suffix(6))
            Text(cert.name.lowercased().contains("gnoix")
                 ? "仅撤销「\(cert.name)」(…\(nameTail))。同名 Gnoix 证书可能属于另一台设备，撤销会让那台设备的应用失效；若为同账号多设备，建议改导入备份 .p12 共用。"
                 : "仅撤销「\(cert.name)」(…\(nameTail))，不会批量撤销或影响其他设备的证书。撤销后由该证书签名的应用需重新签名。")
        }
        .alert("提示", isPresented: Binding(
            get: { revokeToast != nil },
            set: { if !$0 { revokeToast = nil } }
        )) {
            Button("好", role: .cancel) { revokeToast = nil }
        } message: {
            Text(revokeToast ?? "")
        }
    }
    
    // MARK: - 顶部统计面板
    
    private var summaryHeaderView: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(manager.config.appleID.isEmpty ? "当前开发者账户" : manager.config.appleID)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.primary)
                    Text("Team ID: \(manager.currentEffectiveTeamID ?? manager.certInfo.teamID)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Image(systemName: "apple.logo")
                    .font(.system(size: 20))
                    .foregroundColor(.secondary)
            }
            
            Divider()
            
            HStack(spacing: 16) {
                statBlock(title: "云端总证书", value: "\(certificates.count)", color: .blue)
                statBlock(title: "活跃中 (Active)", value: "\(activeCount)", color: .green)
                statBlock(title: "已吊销 (Revoked)", value: "\(revokedCount)", color: .red)
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    private func statBlock(title: String, value: String, color: Color) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .foregroundColor(color)
            Text(title)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
    
    // MARK: - 单个证书条目卡片
    
    private func certificateCard(_ cert: CloudCertItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(cert.displaySourceTitle)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.primary)
                        if let machine = cert.machineName?.trimmingCharacters(in: .whitespacesAndNewlines), !machine.isEmpty {
                            Text("来源: \(machine)")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.blue.opacity(0.12))
                                .foregroundColor(.blue)
                                .clipShape(Capsule())
                        }
                        if !cert.isRevoked && isCurrentLocalCertificate(cert) {
                            Text("本机当前")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.14))
                                .foregroundColor(.green)
                                .clipShape(Capsule())
                        } else if !cert.isRevoked && (cert.machineName ?? cert.name).lowercased().contains("gnoix") {
                            Text("同名 Gnoix · 可能其它设备")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.14))
                                .foregroundColor(.orange)
                                .clipShape(Capsule())
                        }
                    }
                    
                    if !cert.isRevoked {
                        if !cert.relatedApps.isEmpty {
                            Text("关联应用：\(cert.relatedApps.joined(separator: "、"))")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(.orange)
                                .lineLimit(2)
                        } else {
                            Text("本机未检测到关联应用（其它设备或历史工具）")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    
                    Text("序列号: \(cert.serialNumber)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Spacer()
                
                // 状态标签胶囊
                if cert.isRevoked {
                    HStack(spacing: 3) {
                        Circle().fill(Color.red).frame(width: 5.5, height: 5.5)
                        Text("已撤销 (Revoked)")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(Color.red.opacity(0.12))
                    .foregroundColor(.red)
                    .clipShape(Capsule())
                } else {
                    HStack(spacing: 3) {
                        Circle().fill(Color.green).frame(width: 5.5, height: 5.5)
                        Text("活跃生效 (Active)")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(Color.green.opacity(0.12))
                    .foregroundColor(.green)
                    .clipShape(Capsule())
                }
            }
            
            Divider().opacity(0.6)
            
            VStack(alignment: .leading, spacing: 5) {
                if let sha1 = cert.sha1 {
                    HStack {
                        Text("SHA1:")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.secondary)
                        Text(sha1)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            UIPasteboard.general.string = sha1
                            copiedSHA1 = sha1
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                if copiedSHA1 == sha1 { copiedSHA1 = nil }
                            }
                        } label: {
                            Image(systemName: copiedSHA1 == sha1 ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10))
                                .foregroundColor(.purple)
                        }
                    }
                }
                
                HStack {
                    Text("到期时间:")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                    Text("\(cert.formattedExpirationDate) (\(cert.remainingDaysText))")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer()
                    if !cert.isRevoked {
                        Button(role: .destructive) {
                            pendingRevokeCert = cert
                        } label: {
                            HStack(spacing: 4) {
                                if revokingSerial == cert.serialNumber {
                                    ProgressView().scaleEffect(0.7)
                                } else {
                                    Image(systemName: "trash")
                                        .font(.system(size: 10.5))
                                }
                                Text(revokingSerial == cert.serialNumber ? "撤销中..." : "撤销此证书")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.red.opacity(0.10))
                            .foregroundColor(.red)
                            .clipShape(Capsule())
                        }
                        .disabled(revokingSerial != nil)
                    }
                }
            }
        }
        .padding(13)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(cert.isRevoked ? Color.red.opacity(0.2) : Color.green.opacity(0.2), lineWidth: 1)
        )
    }
    
    // MARK: - 机制说明卡片
    
    private var explanationFooterView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 13))
                    .foregroundColor(.blue)
                Text("为什么会出现「已撤销 (Revoked)」的证书？")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(.primary)
            }
            
            Text("""
            1. 苹果个人开发者账号同时可存在的活跃开发证书数量有限；Cloud 证书页仅用于查看与手动管理。
            2. Gnoix 会优先复用本机已有私钥对应的证书；云端存在其它设备或工具证书但仍有名额时，会直接申请新证书，不会重置任何旧证书。
            3. 只有 Apple 返回 7460（证书名额已满）时，才会进入「选择要撤销的证书」步骤：每次只撤销你明确选择的一张，绝不自动批量撤销。
            4. 同一 Apple ID 在多台设备使用时，优先在另一台设备导出证书备份 .p12 后导入共用，无需撤销；撤销证书会让使用它的设备应用失效，需要重新签名安装。
            """)
            .font(.system(size: 11.5))
            .foregroundColor(.secondary)
            .lineSpacing(3)
        }
        .padding(13)
        .background(Color(UIColor.tertiarySystemGroupedBackground))
        .cornerRadius(12)
    }
    
    // MARK: - 数据加载

    private func revokeSingleCert(_ cert: CloudCertItem) {
        revokingSerial = cert.serialNumber
        pendingRevokeCert = nil
        Task {
            do {
                _ = try await AppleAuthService.shared.revokeSingleDevelopmentCertificate(
                    serialNumber: cert.serialNumber,
                    anisetteServerURL: manager.config.anisetteServerURL
                )
                await MainActor.run {
                    revokingSerial = nil
                    hasRevokedAny = true
                    if manager.pendingCertReuseContext != nil {
                        // 从 7460 决策流程进入：收起列表并直接继续原签名/续签，而不是停在列表页
                        presentationMode.wrappedValue.dismiss()
                        manager.retryAfterCertReuseResolution()
                        return
                    }
                    GnoixToastCenter.shared.showSuccess(
                        "已撤销证书 …\(String(cert.serialNumber.suffix(6)))。这不会影响其它证书；如需继续刚才的签名或续签，请返回并重新发起操作。",
                        title: "✅ 已撤销证书"
                    )
                    loadCertificates()
                }
            } catch {
                await MainActor.run {
                    revokingSerial = nil
                    revokeToast = "撤销失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func loadCertificates() {
        isLoading = true
        errorMessage = nil
        Task {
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
                    self.certificates = items
                    self.isLoading = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isLoading = false
                }
            }
        }
    }
}
