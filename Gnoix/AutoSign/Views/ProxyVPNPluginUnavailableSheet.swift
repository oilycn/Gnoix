import SwiftUI
import UniformTypeIdentifiers
import GnoixPluginKit

/// 代理 VPN Sheet 动态容器：
/// 监听 `GnoixProxyVPNRegistry.shared.isPluginLoaded`，插件安装/热加载后当前弹窗立即无缝切换为完整的 `ProxyHomeView`。
struct ProxyVPNHostSheetContainer: View {
    @ObservedObject private var vpnRegistry = GnoixProxyVPNRegistry.shared

    var body: some View {
        if vpnRegistry.isPluginLoaded,
           let pluginView = vpnRegistry.makeHomeView(showsCloseButton: true) {
            NavigationStack {
                pluginView
            }
        } else {
            ProxyVPNPluginUnavailableSheet()
        }
    }
}

/// 未安装 `ProxyVPNPlugin` 时展示的一键联动安装控制台（方案 B）：
/// - 插件（~565 KB）与 VPN 扩展（~11 MB）独立分发，后续代理 UI/订阅热更免重签；
/// - 面板内支持一键联动安装（插件 + 扩展）、单独秒装插件、导入本地 `.gnoixplugin`/扩展包；
/// - 保留宿主内置纯回环开关，未装插件时回环 VPN 仍可独立工作。
struct ProxyVPNPluginUnavailableSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var vpnRegistry = GnoixProxyVPNRegistry.shared
    @ObservedObject private var eligibility = ProxyVPNEligibility.shared
    @ObservedObject private var extensionManager = ProxyVPNExtensionManager.shared

    @State private var localNotice: String? = nil
    @State private var localError: String? = nil

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "network.badge.shield.half.filled")
                            .font(.system(size: 28))
                            .foregroundColor(.blue)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("网络代理与 VPN 组件")
                                .font(.headline)
                            Text("代理插件（约 565 KB）与 VPN 扩展（约 11 MB）独立分发，后续代理功能更新免重签宿主；点击下方按钮即可一键联动装齐。")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 6)

                    if !eligibility.extensionPresent {
                        Button {
                            localNotice = nil
                            localError = nil
                            Task {
                                _ = await extensionManager.downloadAndInstall()
                                eligibility.refresh(force: true)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if extensionManager.isWorking {
                                    ProgressView()
                                } else {
                                    Image(systemName: "arrow.down.circle.fill")
                                }
                                Text(extensionManager.isWorking ? "正在联动安装..." : "一键安装网络代理与 VPN 扩展")
                                    .fontWeight(.semibold)
                            }
                        }
                        .disabled(extensionManager.isWorking)
                    } else {
                        Button {
                            localNotice = nil
                            localError = nil
                            Task {
                                _ = await extensionManager.installProxyPluginOnly()
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if extensionManager.isWorking {
                                    ProgressView()
                                } else {
                                    Image(systemName: "bolt.circle.fill")
                                }
                                Text(extensionManager.isWorking ? "正在安装..." : "一键安装网络代理插件（约 565 KB）")
                                    .fontWeight(.semibold)
                            }
                        }
                        .disabled(extensionManager.isWorking)
                    }

                    if let status = extensionManager.statusMessage ?? localNotice, !status.isEmpty {
                        Text(status)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    if let err = extensionManager.lastError ?? localError, !err.isEmpty {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                } header: {
                    Text("一键安装")
                }

                Section("手动导入 / 更多") {
                    Button {
                        pickLocalProxyPlugin()
                    } label: {
                        Label("导入本地 .gnoixplugin 插件包", systemImage: "doc.badge.plus")
                    }
                    .disabled(extensionManager.isWorking)

                    if !eligibility.extensionPresent {
                        Button {
                            pickLocalVPNExtension()
                        } label: {
                            Label("导入本地 VPN 扩展包", systemImage: "shippingbox")
                        }
                        .disabled(extensionManager.isWorking)
                    }

                    Button {
                        dismiss()
                        NotificationCenter.default.post(name: NSNotification.Name("SwitchToSettingsTab"), object: nil)
                    } label: {
                        Label("前往设置 → 插件管理", systemImage: "puzzlepiece.extension")
                    }
                }

                Section("内置纯回环兜底") {
                    HStack {
                        Text("状态")
                        Spacer()
                        Text(vpnRegistry.statusDisplayText)
                            .foregroundColor(vpnRegistry.isEnabled ? .green : .secondary)
                    }

                    if eligibility.isAvailable {
                        Button(vpnRegistry.isEnabled ? "断开纯回环" : "开启纯回环（10.7.0.1）") {
                            Task {
                                if vpnRegistry.isEnabled {
                                    await vpnRegistry.stop()
                                } else {
                                    await vpnRegistry.startLoopbackOnlyIfNeeded()
                                }
                            }
                        }
                        .disabled(vpnRegistry.isBusy)
                    } else {
                        Text(eligibility.unavailableReason ?? "当前签名未包含 VPN 扩展权限")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }

                    if let err = vpnRegistry.lastError, !err.isEmpty {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }
            }
            .navigationTitle("网络代理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func pickLocalProxyPlugin() {
        localNotice = nil
        localError = nil
        var types: [UTType] = []
        if let custom = UTType(filenameExtension: "gnoixplugin") { types.append(custom) }
        types.append(.zip)
        types.append(.data)
        DocumentPickerHelper.pickDocument(contentTypes: types, asCopy: true) { url in
            Task { @MainActor in
                do {
                    let manifest = try ModulePluginLoader.shared.installPlugin(
                        from: url,
                        expectedID: ProxyVPNExtensionManager.proxyPluginID
                    )
                    _ = ModulePluginLoader.shared.loadAll()
                    localNotice = "已安装 \(manifest.name) v\(manifest.version)"
                    localError = nil
                } catch {
                    localError = error.localizedDescription
                }
            }
        }
    }

    private func pickLocalVPNExtension() {
        localNotice = nil
        localError = nil
        var types: [UTType] = []
        if let custom = UTType(filenameExtension: "gnoixvpnext") { types.append(custom) }
        if let appex = UTType(filenameExtension: "appex") { types.append(appex) }
        types.append(.zip)
        types.append(.data)
        DocumentPickerHelper.pickDocument(contentTypes: types, asCopy: true) { url in
            Task { @MainActor in
                _ = await extensionManager.importPackage(from: url)
                eligibility.refresh(force: true)
            }
        }
    }
}
