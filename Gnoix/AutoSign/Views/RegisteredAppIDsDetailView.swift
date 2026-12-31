import SwiftUI
import UniformTypeIdentifiers

/// 苹果开发者平台已注册 App ID 配额与明细详情视图
struct RegisteredAppIDsDetailView: View {
    /// 仅作为根 Sheet 展示时需要左上角「关闭」；被设置页 NavigationLink 推入时让系统显示唯一返回按钮。
    let showsCloseButton: Bool

    @ObservedObject private var manager = AutoSignManager.shared
    @Environment(\.presentationMode) var presentationMode
    
    @State private var reuseTargetBundleID: String? = nil
    @State private var showingIPAPicker: Bool = false
    @State private var resultAlertTitle: String = ""
    @State private var resultAlertMessage: String = ""
    @State private var showingResultAlert: Bool = false

    init(showsCloseButton: Bool = false) {
        self.showsCloseButton = showsCloseButton
    }
    
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // MARK: - 1. 配额卡片
                if manager.isProcessing {
                    HStack(spacing: 12) {
                        ProgressView()
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在复用 App ID 签名安装《\(manager.currentSigningAppName)》")
                                .font(.system(size: 13, weight: .semibold))
                            Text(manager.statusMessage)
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                    }
                    .padding(14)
                    .background(Color.blue.opacity(0.08))
                    .cornerRadius(14)
                }
                
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("App ID 周配额")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(.secondary)
                                if !manager.displayedActiveAppleID.isEmpty {
                                    Text(manager.displayedActiveAppleID)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color(UIColor.tertiarySystemFill), in: Capsule())
                                }
                            }

                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("\(manager.displayedUsedAppIDQuota)")
                                    .font(.system(size: 26, weight: .bold, design: .rounded))
                                Text("/ \(manager.displayedMaxAppIDQuota)")
                                    .font(.system(size: 14, weight: .medium, design: .rounded))
                                    .foregroundColor(.secondary)
                            }
                        }

                        Spacer()

                        ZStack {
                            Circle()
                                .stroke(Color(UIColor.tertiarySystemFill), lineWidth: 5)
                                .frame(width: 46, height: 46)
                            Circle()
                                .trim(from: 0.0, to: CGFloat(min(manager.displayedMaxAppIDQuota, manager.displayedUsedAppIDQuota)) / CGFloat(max(1, manager.displayedMaxAppIDQuota)))
                                .stroke(manager.displayedRemainingAppIDQuota == 0 ? Color.red : Color.green,
                                        style: StrokeStyle(lineWidth: 5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .frame(width: 46, height: 46)

                            Text("\(manager.displayedRemainingAppIDQuota)")
                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                .foregroundColor(manager.displayedRemainingAppIDQuota == 0 ? .red : .green)
                        }
                    }

                    AppIDQuotaSlotBar(
                        liveCount: manager.displayedRegisteredAppIDs.count,
                        coolingCount: manager.displayedCoolingHistoryAppIDs.count,
                        unknownCount: manager.displayedUnknownHistoricalAppIDQuota,
                        maxQuota: manager.displayedMaxAppIDQuota,
                        barHeight: 5.5,
                        spacing: 4
                    )

                    HStack(spacing: 12) {
                        quotaLegendItem(color: .blue.opacity(0.85), text: "存活 \(manager.displayedRegisteredAppIDs.count)")
                        if !manager.displayedCoolingHistoryAppIDs.isEmpty {
                            quotaLegendItem(color: .orange, text: "冷却 \(manager.displayedCoolingHistoryAppIDs.count)")
                        }
                        if manager.displayedUnknownHistoricalAppIDQuota > 0 {
                            quotaLegendItem(color: .secondary.opacity(0.4), text: "历史 \(manager.displayedUnknownHistoricalAppIDQuota)")
                        }
                        quotaLegendItem(color: .green, text: "可用 \(manager.displayedRemainingAppIDQuota)")
                        Spacer()
                    }

                    Text("续签只刷新描述文件，App ID 满 7 天自动释放。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)

                    if manager.displayedRemainingAppIDQuota < max(0, manager.displayedMaxAppIDQuota - manager.displayedRegisteredAppIDs.count) {
                        if manager.displayedUnknownHistoricalAppIDQuota > 0 {
                            Text("提示：近 7 天已有已删除/注销的历史 App ID 仍占用名额（账本已追踪 \(manager.displayedCoolingHistoryAppIDs.count) 个，另有 \(manager.displayedUnknownHistoricalAppIDQuota) 个为开启账本前已被苹果抹除的占用），删除不会退回剩余次数。")
                                .font(.system(size: 11))
                                .foregroundColor(.orange)
                        } else {
                            Text("提示：下方 7 天历史账本中的已注销 App ID 仍占用本周新建名额，需等各自 7 天冷却到期后自动释放。")
                                .font(.system(size: 11))
                                .foregroundColor(.orange)
                        }
                    }
                }
                .padding(16)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(14)
                
                // MARK: - 2. 已登记列表
                if manager.displayedRegisteredAppIDs.isEmpty && manager.displayedCoolingHistoryAppIDs.isEmpty {
                    VStack(spacing: 10) {
                        Text(manager.isLoggedInApple ? "暂无已登记 App ID" : "未登录 Apple ID")
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                        
                        if manager.isLoggedInApple {
                            Button("刷新列表") {
                                Task {
                                    _ = await manager.fetchAccountAppIDs(force: true)
                                }
                            }
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.accentColor)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(14)
                } else {
                    if !manager.displayedRegisteredAppIDs.isEmpty {
                        appIDSection(
                            title: "现存存活 (\(manager.displayedRegisteredAppIDs.count))",
                            items: manager.displayedRegisteredAppIDs,
                            isCoolingSection: false
                        )
                    }
                    
                    if !manager.displayedCoolingHistoryAppIDs.isEmpty {
                        appIDSection(
                            title: "7 天历史账本 · 已注销冷却中 (\(manager.displayedCoolingHistoryAppIDs.count))",
                            items: manager.displayedCoolingHistoryAppIDs,
                            isCoolingSection: true
                        )
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("App ID 配额")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                if manager.isFetchingAppIDs {
                    ProgressView().scaleEffect(0.8)
                } else {
                    Button(action: {
                        Task {
                            _ = await manager.fetchAccountAppIDs(force: true)
                        }
                    }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .medium))
                    }
                }
            }
        }
        .refreshable {
            _ = await manager.fetchAccountAppIDs(force: true)
        }
        .onAppear {
            if manager.displayedRegisteredAppIDs.isEmpty && manager.isLoggedInApple {
                Task {
                    _ = await manager.fetchAccountAppIDs()
                }
            }
        }
        .fileImporter(
            isPresented: $showingIPAPicker,
            allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data, UTType(filenameExtension: "tipa") ?? .data, .item],
            allowsMultipleSelection: false
        ) { result in
            guard let targetBundleID = reuseTargetBundleID else { return }
            switch result {
            case .success(let urls):
                guard let pickedURL = urls.first else { return }
                let didStartAccess = pickedURL.startAccessingSecurityScopedResource()
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("reuse_\(UUID().uuidString)_\(pickedURL.lastPathComponent)")
                do {
                    try? FileManager.default.removeItem(at: tempURL)
                    try FileManager.default.copyItem(at: pickedURL, to: tempURL)
                    if didStartAccess { pickedURL.stopAccessingSecurityScopedResource() }
                    Task {
                        let res = await manager.installExternalIPA(url: tempURL, targetBundleIDOverride: targetBundleID)
                        await MainActor.run {
                            if res.success {
                                GnoixToastCenter.shared.showSuccess(res.message, title: "借壳安装完成")
                            } else {
                                resultAlertTitle = "安装未完成"
                                resultAlertMessage = res.message
                                showingResultAlert = true
                            }
                        }
                    }
                } catch {
                    if didStartAccess { pickedURL.stopAccessingSecurityScopedResource() }
                    resultAlertTitle = "读取 IPA 失败"
                    resultAlertMessage = error.localizedDescription
                    showingResultAlert = true
                }
            case .failure(let error):
                resultAlertTitle = "选择文件失败"
                resultAlertMessage = error.localizedDescription
                showingResultAlert = true
            }
        }
        .alert(resultAlertTitle, isPresented: $showingResultAlert) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(resultAlertMessage)
        }
    }
    
    @ViewBuilder
    private func appIDSection(title: String, items: [RegisteredAppID], isCoolingSection: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)
            
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(displayFriendlyName(for: item))
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(isCoolingSection ? .secondary : .primary)
                                .lineLimit(1)
                            
                            if isCoolingSection {
                                Text("已注销·冷却中")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.orange.opacity(0.14))
                                    .foregroundColor(.orange)
                                    .clipShape(Capsule())
                            } else if item.isAlignedWithProfile {
                                Text("真机签名")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.green.opacity(0.12))
                                    .foregroundColor(.green)
                                    .clipShape(Capsule())
                            }
                            
                            Spacer()
                            
                            Text(item.detailedRemainingText)
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(daysBadgeColor(item.daysRemaining).opacity(0.12))
                                .foregroundColor(daysBadgeColor(item.daysRemaining))
                                .clipShape(Capsule())
                        }
                        
                        HStack(spacing: 6) {
                            Text(item.bundleIdentifier)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            
                            if isDuplicateLegacyAppID(item.bundleIdentifier) {
                                Text("历史重复·等待释放")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.orange.opacity(0.12))
                                    .foregroundColor(.orange)
                                    .clipShape(Capsule())
                            }
                            
                            Spacer()
                            
                            if item.expirationDate != nil {
                                Text("释放 \(item.formattedExpirationDate)")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(.secondary)
                            }
                            
                            if !isCoolingSection && canReuseAppID(item) {
                                Button {
                                    reuseTargetBundleID = item.bundleIdentifier
                                    showingIPAPicker = true
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.system(size: 9.5, weight: .semibold))
                                        Text("借壳安装")
                                            .font(.system(size: 10.5, weight: .semibold))
                                    }
                                    .foregroundColor(.blue)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(Color.blue.opacity(0.12))
                                    .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(manager.isProcessing)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    
                    if index < items.count - 1 {
                        Divider().padding(.leading, 16)
                    }
                }
            }
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(14)
        }
    }
    
    @ViewBuilder
    private func quotaLegendItem(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
        }
    }

    private func daysBadgeColor(_ days: Int) -> Color {
        if days >= 3 { return .green }
        if days >= 1 { return .orange }
        return .red
    }
    
    private func displayFriendlyName(for item: RegisteredAppID) -> String {
        let bID = item.bundleIdentifier.lowercased()
        let isExt = IPAParserService.isMultitaskProcessExtension(bID)
        // 系统分享扩展与宿主同属 gnoix 前缀，单独标记，避免配额列表出现两个同名「Gnoix」
        let isShareExt = bID.split(separator: ".").contains("share")
        if bID.contains("cn.oily.ww") {
            return "企业微信"
        } else if bID.contains("livecontainer") {
            if isExt { return "LiveProcess" }
            if isShareExt { return "LiveContainer Share" }
            return "LiveContainer"
        } else if bID.contains("gnoix") || bID.contains("wftvios") || bID.contains("cn.oily.wftv") {
            if isExt { return "Gnoix Process" }
            if isShareExt { return "Gnoix Share" }
            return "Gnoix"
        }
        
        var n = item.name
        if n.contains("iOS Team Provisioning Profile: ") {
            n = n.replacingOccurrences(of: "iOS Team Provisioning Profile: ", with: "")
        }
        return n.isEmpty ? "已登记应用" : n
    }
    
    private func isDuplicateLegacyAppID(_ bID: String) -> Bool {
        let parts = bID.split(separator: ".")
        if parts.count >= 2 && parts[parts.count - 1].caseInsensitiveCompare(parts[parts.count - 2]) == .orderedSame {
            return true
        }
        return false
    }
    
    private func canReuseAppID(_ item: RegisteredAppID) -> Bool {
        let bID = item.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bID.isEmpty, bID != "*", !bID.hasSuffix(".*") else { return false }
        let teamID = manager.currentEffectiveTeamID
        if IPAParserService.isHostApplication(bundleID: bID, appName: item.name, specificTeamID: teamID) {
            return false
        }
        if IPAParserService.isMultitaskProcessExtension(bID, specificTeamID: teamID) {
            return false
        }
        return true
    }
}
