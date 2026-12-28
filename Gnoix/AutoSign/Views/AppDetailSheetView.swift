import SwiftUI
import UIKit

/// 已安装应用的专属详细信息与管理操作面板 (Bottom Sheet)
public struct AppDetailSheetView: View {
    public let app: SideloadedApp
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject var manager = AutoSignManager.shared

    @State private var isRenewing: Bool = false
    @State private var isResigning: Bool = false
    @State private var showingImagePicker: Bool = false
    @State private var customSelectedImage: UIImage? = nil
    @State private var showingUninstallConfirm: Bool = false
    @State private var showingDeactivateConfirm: Bool = false
    @State private var showingSlotSwapDialog: Bool = false
    @State private var isSwitchingState: Bool = false
    @State private var showingCopiedToast: Bool = false
    @State private var activeShareURL: URL? = nil

    public init(app: SideloadedApp) {
        self.app = app
    }

    // 获取实时的当前应用状态 (若在列表中已更新)
    private var currentApp: SideloadedApp {
        manager.sideloadedApps.first(where: { $0.bundleID == app.bundleID }) ?? app
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // MARK: - 1. 顶部 Hero 卡片
                    HStack(spacing: 14) {
                        AppIconView(app: currentApp, size: 56)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(currentApp.appName)
                                    .font(.system(size: 17, weight: .bold))
                                    .lineLimit(1)

                                if currentApp.isHostApp {
                                    Text("本机")
                                        .font(.system(size: 10, weight: .semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.purple.opacity(0.12))
                                        .foregroundColor(.purple)
                                        .clipShape(Capsule())
                                }
                            }

                            HStack(spacing: 8) {
                                Text("版本 \(currentApp.version.isEmpty ? "1.0" : currentApp.version)")
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)

                                if manager.signingRoute(for: currentApp) == .customCertificate {
                                    Text("本地证书")
                                        .font(.system(size: 11, weight: .medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Color.green.opacity(0.12))
                                        .foregroundColor(.green)
                                        .clipShape(Capsule())
                                } else {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(daysColor(currentApp.daysRemaining))
                                            .frame(width: 6, height: 6)
                                        Text(currentApp.daysRemaining > 0 ? "剩余 \(currentApp.daysRemaining) 天" : "已过期")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundColor(daysColor(currentApp.daysRemaining))
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(daysColor(currentApp.daysRemaining).opacity(0.12))
                                    .clipShape(Capsule())
                                }
                            }
                        }

                        Spacer()
                    }
                    .padding(14)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(14)

                    // MARK: - 1.5 实时签名/续签状态进度横幅 (杜绝进度信息被当前 Sheet 挡在主界面背后)
                    if isResigning || isRenewing || manager.isProcessing {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .scaleEffect(0.85)
                                Text(manager.statusMessage.isEmpty ? (isResigning ? "正在重新签名并写入桌面..." : "正在执行快速续签...") : manager.statusMessage)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(.accentColor)
                                    .lineLimit(2)
                                Spacer()
                                Text("\(Int(max(0.05, manager.progress) * 100))%")
                                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                                    .foregroundColor(.accentColor)
                            }
                            ProgressView(value: max(0.05, manager.progress), total: 1.0)
                                .progressViewStyle(LinearProgressViewStyle())
                        }
                        .padding(14)
                        .background(Color.accentColor.opacity(0.08))
                        .cornerRadius(14)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(Color.accentColor.opacity(0.25), lineWidth: 1)
                        )
                    }

                    // MARK: - 2. 操作卡片
                    VStack(spacing: 0) {
                        Button(action: performResign) {
                            HStack {
                                Text("重新签名")
                                    .font(.system(size: 15))
                                    .foregroundColor(.primary)
                                Spacer()
                                if isResigning {
                                    ProgressView().scaleEffect(0.8)
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(.secondary.opacity(0.5))
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                        }
                        .disabled(isResigning || isRenewing || manager.isProcessing)

                        Divider().padding(.leading, 16)

                        if manager.signingRoute(for: currentApp) == .appleID {
                            Button(action: performRenew) {
                                HStack {
                                    Text("快速续签")
                                        .font(.system(size: 15))
                                        .foregroundColor(.primary)
                                    Spacer()
                                    if isRenewing {
                                        ProgressView().scaleEffect(0.8)
                                    } else {
                                        Text("\(currentApp.daysRemaining)天")
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundColor(daysColor(currentApp.daysRemaining))
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 13)
                            }
                            .disabled(isRenewing || isResigning || manager.isProcessing)

                            Divider().padding(.leading, 16)
                        }

                        if let ipaURL = manager.getAvailableIPAURL(for: currentApp) {
                            if manager.signingRoute(for: currentApp) == .customCertificate {
                                Button(action: {
                                    let res = manager.installExistingAppViaOTA(currentApp)
                                    presentationMode.wrappedValue.dismiss()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                        manager.alertMessage = res.message
                                        manager.showingAlert = true
                                    }
                                }) {
                                    HStack {
                                        Text("OTA 直装")
                                            .font(.system(size: 15))
                                            .foregroundColor(.primary)
                                        Spacer()
                                        Image(systemName: "bolt.fill")
                                            .foregroundColor(.yellow)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 13)
                                }

                                Divider().padding(.leading, 16)
                            } else if manager.signingRoute(for: currentApp) == .appleID {
                                Button(action: performReinstall) {
                                    HStack {
                                        Text("写入桌面")
                                            .font(.system(size: 15))
                                            .foregroundColor(.primary)
                                        Spacer()
                                        Image(systemName: "arrow.down.app.fill")
                                            .foregroundColor(.blue)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 13)
                                }

                                Divider().padding(.leading, 16)
                            }

                            Button(action: {
                                activeShareURL = ipaURL
                            }) {
                                HStack {
                                    Text("导出已签名 IPA")
                                        .font(.system(size: 15))
                                        .foregroundColor(.primary)
                                    Spacer()
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.system(size: 14))
                                        .foregroundColor(.secondary)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 13)
                            }

                            Divider().padding(.leading, 16)
                        }

                        Button(action: {
                            showingImagePicker = true
                        }) {
                            HStack {
                                Text("更换图标")
                                    .font(.system(size: 15))
                                    .foregroundColor(.primary)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                        }
                    }
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(14)

                    // MARK: - 3. 详细信息卡片
                    VStack(spacing: 0) {
                        Button(action: {
                            UIPasteboard.general.string = currentApp.bundleID
                            withAnimation {
                                showingCopiedToast = true
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                withAnimation {
                                    showingCopiedToast = false
                                }
                            }
                        }) {
                            HStack {
                                Text("Bundle ID")
                                    .font(.system(size: 14))
                                    .foregroundColor(.primary)
                                Spacer()
                                Text(currentApp.bundleID)
                                    .font(.system(size: 12.5, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                Image(systemName: showingCopiedToast ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 11))
                                    .foregroundColor(showingCopiedToast ? .green : .secondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                        }

                        Divider().padding(.leading, 16)

                        HStack {
                            Text("描述文件到期")
                                .font(.system(size: 14))
                                .foregroundColor(.primary)
                            Spacer()
                            Text(activeProvisionExpirationText)
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)

                        Divider().padding(.leading, 16)

                        if manager.signingRoute(for: currentApp) == .customCertificate {
                            HStack {
                                Text("授权模式")
                                    .font(.system(size: 14))
                                    .foregroundColor(.primary)
                                Spacer()
                                Text("本地独立证书")
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)

                            Divider().padding(.leading, 16)
                        }

                        HStack {
                            Text("Team ID")
                                .font(.system(size: 14))
                                .foregroundColor(.primary)
                            Spacer()
                            Text(manager.certInfo.teamID)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)

                        if let signedEmail = currentApp.signedAppleID, !signedEmail.isEmpty {
                            Divider().padding(.leading, 16)

                            HStack {
                                Text("签名账号")
                                    .font(.system(size: 14))
                                    .foregroundColor(.primary)
                                Spacer()
                                Text(signedEmail)
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                        } else if !manager.config.appleID.isEmpty {
                            Divider().padding(.leading, 16)

                            HStack {
                                Text("Apple ID")
                                    .font(.system(size: 14))
                                    .foregroundColor(.primary)
                                Spacer()
                                Text(manager.config.appleID)
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                        }

                        Divider().padding(.leading, 16)

                        HStack {
                            Text("离线包")
                                .font(.system(size: 14))
                                .foregroundColor(.primary)
                            Spacer()
                            if let ipaURL = manager.getAvailableIPAURL(for: currentApp),
                               let attrs = try? FileManager.default.attributesOfItem(atPath: ipaURL.path),
                               let size = attrs[.size] as? Int64 {
                                let mb = Double(size) / (1024.0 * 1024.0)
                                Text(String(format: "%.1f MB", mb))
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                            } else {
                                Text("未缓存")
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                    }
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(14)

                    // MARK: - 4. 休眠切换与卸载操作
                    if !currentApp.isHostApp {
                        if currentApp.isInactive {
                            Button(action: {
                                if manager.needsSlotSwapForActivation && !manager.swappableActiveApps.isEmpty {
                                    showingSlotSwapDialog = true
                                } else {
                                    performActivateInSheet(swapOut: nil)
                                }
                            }) {
                                HStack(spacing: 6) {
                                    Spacer()
                                    if isSwitchingState {
                                        ProgressView().scaleEffect(0.8)
                                    } else {
                                        Image(systemName: "bolt.circle.fill")
                                            .font(.system(size: 14))
                                    }
                                    Text("恢复")
                                        .font(.system(size: 14, weight: .semibold))
                                    Spacer()
                                }
                                .foregroundColor(.indigo)
                                .padding(.vertical, 13)
                                .background(Color.indigo.opacity(0.12))
                                .cornerRadius(14)
                            }
                            .disabled(isSwitchingState || isResigning || isRenewing || manager.isProcessing)
                        } else if manager.getAvailableIPAURL(for: currentApp) != nil {
                            Button(action: {
                                showingDeactivateConfirm = true
                            }) {
                                HStack(spacing: 6) {
                                    Spacer()
                                    if isSwitchingState {
                                        ProgressView().scaleEffect(0.8)
                                    } else {
                                        Image(systemName: "moon.zzz.fill")
                                            .font(.system(size: 14))
                                    }
                                    Text("休眠")
                                        .font(.system(size: 14, weight: .medium))
                                    Spacer()
                                }
                                .foregroundColor(.indigo)
                                .padding(.vertical, 13)
                                .background(Color(UIColor.secondarySystemGroupedBackground))
                                .cornerRadius(14)
                            }
                            .disabled(isSwitchingState || isResigning || isRenewing || manager.isProcessing)
                        }

                        Button(action: {
                            showingUninstallConfirm = true
                        }) {
                            HStack {
                                Spacer()
                                Text("卸载应用")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(.red)
                                Spacer()
                            }
                            .padding(.vertical, 13)
                            .background(Color(UIColor.secondarySystemGroupedBackground))
                            .cornerRadius(14)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("应用管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
            .sheet(isPresented: $showingImagePicker) {
                ImagePickerSheet(selectedImage: $customSelectedImage)
            }
            .onChange(of: customSelectedImage) { img in
                if let img = img {
                    manager.updateAppIcon(for: currentApp.bundleID, image: img)
                    customSelectedImage = nil
                }
            }
            .sheet(isPresented: Binding(
                get: { activeShareURL != nil },
                set: { if !$0 { activeShareURL = nil } }
            )) {
                if let u = activeShareURL {
                    ShareSheetView(activityItems: [u])
                }
            }
            .alert(isPresented: $showingUninstallConfirm) {
                Alert(
                    title: Text("确认卸载《\(currentApp.appName)》？"),
                    message: Text("卸载后将清理本地记录并释放该应用的 7 天签名名额。"),
                    primaryButton: .destructive(Text("确认卸载")) {
                        presentationMode.wrappedValue.dismiss()
                        Task {
                            try? await Task.sleep(nanoseconds: 250_000_000)
                            await MainActor.run {
                                manager.removeSideloadedApp(currentApp)
                            }
                        }
                    },
                    secondaryButton: .cancel(Text("取消"))
                )
            }
        }
        .alert("将《\(currentApp.appName)》设为休眠？", isPresented: $showingDeactivateConfirm) {
            Button("休眠") {
                performDeactivateInSheet()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("休眠前会尝试备份应用沙盒数据（Documents / Library）并卸载桌面图标以释放 1 个名额；恢复时会自动重签并还原数据（系统钥匙串 Keychain 凭据受 iOS 限制无法保留）。")
        }
        .confirmationDialog(
            "免费账号已达 3 个活跃应用上限",
            isPresented: $showingSlotSwapDialog,
            titleVisibility: .visible
        ) {
            ForEach(manager.swappableActiveApps) { activeApp in
                Button("先休眠《\(activeApp.appName)》并激活《\(currentApp.appName)》") {
                    performActivateInSheet(swapOut: activeApp)
                }
            }
            Button("直接尝试激活（不休眠其他应用）") {
                performActivateInSheet(swapOut: nil)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("请选择要暂时休眠的活跃应用以腾出 1 个签名名额（本地安装包会保留，随时可再恢复）。")
        }
    }

    // MARK: - 业务操作方法

    private func performDeactivateInSheet() {
        isSwitchingState = true
        Task {
            let res = await manager.deactivateApp(currentApp)
            await MainActor.run {
                isSwitchingState = false
                presentationMode.wrappedValue.dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    manager.alertMessage = res.message
                    manager.showingAlert = true
                }
            }
        }
    }

    private func performActivateInSheet(swapOut: SideloadedApp?) {
        isSwitchingState = true
        Task {
            let res = await manager.activateApp(currentApp, swapOutApp: swapOut)
            await MainActor.run {
                isSwitchingState = false
                presentationMode.wrappedValue.dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    manager.alertMessage = res.message
                    manager.showingAlert = true
                }
            }
        }
    }

    private func performResign() {
        isResigning = true
        Task {
            let res = await manager.resignAndInstallApp(currentApp)
            await MainActor.run {
                isResigning = false
                // 先关闭当前详情 Sheet，再弹出主界面结果模态框，避免结果弹窗被当前 Sheet 挡在底下
                presentationMode.wrappedValue.dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    manager.alertMessage = res.message
                    manager.showingAlert = true
                }
            }
        }
    }

    private func performRenew() {
        if manager.shouldPromptReLoginForGrandSlamTicket {
            presentationMode.wrappedValue.dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                manager.showingMissingGrandSlamTicketPrompt = true
            }
            return
        }
        isRenewing = true
        Task {
            let res = await manager.renewSingleApp(currentApp)
            await MainActor.run {
                isRenewing = false
                presentationMode.wrappedValue.dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    manager.alertMessage = res.message
                    manager.showingAlert = true
                }
            }
        }
    }

    private func performReinstall() {
        presentationMode.wrappedValue.dismiss()
        Task {
            let res = await manager.installExistingAppToSpringboard(currentApp)
            await MainActor.run {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    manager.alertMessage = res.message
                    manager.showingAlert = true
                }
            }
        }
    }

    private var activeProvisionExpirationText: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        if currentApp.isHostApp,
           let hostExp = SigningEngine.shared.inspectHostEmbeddedCertificate()?.expirationDate {
            return formatter.string(from: hostExp)
        }
        return formatter.string(from: currentApp.expirationDate)
    }

    private func daysColor(_ days: Int) -> Color {
        if days > 3 {
            return .green
        } else if days > 0 {
            return .orange
        } else {
            return .red
        }
    }
}
