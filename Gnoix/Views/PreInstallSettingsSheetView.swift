//
//  PreInstallSettingsSheetView.swift
//  Gnoix
//
//  安装前配置页（由 InstallTargetPickerModal 的「安装设置」入口打开）。
//  普通用户无需进入即可一键安装；高级用户可在此一次配齐图标/名称/版本/ID、
//  插件注入（公共库 + .dylib/.deb）、扩展策略、权限/瘦身与沙盒默认选项。
//

import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit

public struct PreInstallSettingsSheetView: View {
    @Binding public var settings: PreInstallSettings
    public let originalAppName: String
    public let originalBundleID: String?
    public let originalVersion: String?
    public let originalIcon: UIImage?
    public let localIPAURL: URL?
    public let signingRoute: SigningRoute
    public let isAdHocDirectSignMode: Bool
    /// 当前弹窗内预选的安装目的地（沙盒 / 主屏幕），用于隐藏不生效的设置项；nil 表示未确定（两者均展示）
    public let destination: MarketInstallDestination?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedPhotoItem: PhotosPickerItem? = nil
    @State private var cachedCustomIcon: UIImage? = nil
    @State private var showTweakImporter: Bool = false
    @State private var importErrorMessage: String? = nil
    @State private var showingResetConfirm: Bool = false

    @State private var sharedTweaks: [ContainerTweakItem] = []
    @State private var detectedExtensions: [IPAParserService.IPAExtensionInfo] = []
    @State private var isScanningExtensions: Bool = false
    @State private var hasScannedExtensions: Bool = false
    @State private var extensionSelectionModeTag: Int = 0 // 0=auto, 1=keepAll, 2=custom, 3=removeAll
    @State private var customSelectedExtensions: Set<String> = []

    public init(
        settings: Binding<PreInstallSettings>,
        originalAppName: String,
        originalBundleID: String? = nil,
        originalVersion: String? = nil,
        originalIcon: UIImage? = nil,
        localIPAURL: URL? = nil,
        signingRoute: SigningRoute = .automatic,
        isAdHocDirectSignMode: Bool = false,
        destination: MarketInstallDestination? = nil
    ) {
        self._settings = settings
        self.originalAppName = originalAppName
        self.originalBundleID = originalBundleID
        self.originalVersion = originalVersion
        self.originalIcon = originalIcon
        self.localIPAURL = localIPAURL
        self.signingRoute = signingRoute
        self.isAdHocDirectSignMode = isAdHocDirectSignMode
        self.destination = destination
    }

    /// 目的地明确为沙盒容器时，隐藏仅主屏幕签名生效的选项（Bundle ID 修改 / 扩展策略 / 仅导出）
    private var isSandboxDestination: Bool {
        destination == .sandbox
    }

    private var showsSandboxSection: Bool {
        if destination == .sandbox { return true }
        if destination == .springboard { return false }
        return !isAdHocDirectSignMode
    }

    private var previewIconImage: UIImage? {
        cachedCustomIcon ?? originalIcon
    }

    private var tweakUTTypes: [UTType] {
        var types: [UTType] = [.data, .item]
        if let dylib = UTType(filenameExtension: "dylib") { types.insert(dylib, at: 0) }
        if let deb = UTType(filenameExtension: "deb") { types.insert(deb, at: 0) }
        return types
    }

    public var body: some View {
        NavigationStack {
            Form {
                appearanceSection
                tweaksSection
                if !isSandboxDestination {
                    extensionsSection
                }
                enhancementsSection
                if showsSandboxSection {
                    sandboxSection
                }
            }
            .navigationTitle("安装设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("重置") {
                        showingResetConfirm = true
                    }
                    .foregroundColor(.red)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        syncExtensionModeToBinding()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .confirmationDialog("重置全部安装设置？", isPresented: $showingResetConfirm, titleVisibility: .visible) {
                Button("重置", role: .destructive) {
                    resetAllSettings()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("图标、名称、版本、Bundle ID、插件注入与扩展策略将全部恢复默认。")
            }
            .onAppear {
                cachedCustomIcon = settings.customIconPNGData.flatMap { UIImage(data: $0) }
                switch settings.extensionMode {
                case .automatic:
                    extensionSelectionModeTag = 0
                case .keepAllCompatible:
                    extensionSelectionModeTag = 1
                case .custom(let names):
                    extensionSelectionModeTag = 2
                    customSelectedExtensions = names
                case .removeAll:
                    extensionSelectionModeTag = 3
                }
            }
            .onChange(of: settings.customIconPNGData) { newData in
                cachedCustomIcon = newData.flatMap { UIImage(data: $0) }
            }
            .task {
                let tweaks = await Task.detached(priority: .userInitiated) {
                    await MainActor.run { GnoixContainerManager.shared.getSharedTweaks() }
                }.value
                sharedTweaks = tweaks
            }
            .task(id: "\(localIPAURL?.path ?? "")|\(extensionSelectionModeTag)") {
                guard !isSandboxDestination,
                      extensionSelectionModeTag == 2,
                      !hasScannedExtensions,
                      let url = localIPAURL else { return }
                isScanningExtensions = true
                let details = await Task.detached(priority: .userInitiated) {
                    IPAParserService.shared.inspectExtensionDetailsInIPA(at: url)
                }.value
                detectedExtensions = details
                hasScannedExtensions = true
                if customSelectedExtensions.isEmpty {
                    customSelectedExtensions = Set(details.filter { isExtensionCompatible($0) }.map(\.name))
                }
                if extensionSelectionModeTag == 2 {
                    syncExtensionModeToBinding()
                }
                isScanningExtensions = false
            }
            .onChange(of: selectedPhotoItem) { newItem in
                guard let newItem else { return }
                Task {
                    guard let data = try? await newItem.loadTransferable(type: Data.self) else { return }
                    let encoded: (UIImage, Data)? = await Task.detached(priority: .userInitiated) {
                        guard let raw = UIImage(data: data) else { return nil }
                        let resized = Self.downscaleImage(raw, maxSide: 512)
                        guard let png = resized.pngData() else { return nil }
                        return (resized, png)
                    }.value
                    if let (resized, png) = encoded {
                        await MainActor.run {
                            cachedCustomIcon = resized
                            settings.customIconPNGData = png
                        }
                    }
                }
            }
            .onChange(of: extensionSelectionModeTag) { _ in
                syncExtensionModeToBinding()
            }
            .onChange(of: customSelectedExtensions) { _ in
                if extensionSelectionModeTag == 2 {
                    syncExtensionModeToBinding()
                }
            }
            .fileImporter(
                isPresented: $showTweakImporter,
                allowedContentTypes: tweakUTTypes,
                allowsMultipleSelection: true
            ) { result in
                handleTweakImport(result)
            }
            .alert("导入失败", isPresented: Binding(
                get: { importErrorMessage != nil },
                set: { if !$0 { importErrorMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(importErrorMessage ?? "")
            }
        }
    }

    // MARK: - 1. 外观与标识

    private var appearanceSection: some View {
        Section {
            HStack(spacing: 14) {
                if let img = previewIconImage {
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
                        )
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.blue.opacity(0.14))
                            .frame(width: 56, height: 56)
                        Image(systemName: "app.fill")
                            .font(.system(size: 24))
                            .foregroundColor(.blue)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(settings.customIconPNGData != nil ? "已选用自定义图标" : "应用图标")
                        .font(.system(size: 14, weight: .semibold))
                    HStack(spacing: 10) {
                        PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                            Label("选择相册图片", systemImage: "photo.on.rectangle")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        if settings.customIconPNGData != nil {
                            Button("还原") {
                                settings.customIconPNGData = nil
                                selectedPhotoItem = nil
                            }
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(.red)
                        }
                    }
                }
            }
            .padding(.vertical, 4)

            HStack {
                Text("软件名称")
                    .frame(width: 78, alignment: .leading)
                TextField(originalAppName, text: Binding(
                    get: { settings.customDisplayName ?? "" },
                    set: { settings.customDisplayName = $0.isEmpty ? nil : $0 }
                ))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }

            HStack {
                Text("版本号")
                    .frame(width: 78, alignment: .leading)
                TextField(originalVersion ?? "保持原版本", text: Binding(
                    get: { settings.customVersion ?? "" },
                    set: { settings.customVersion = $0.isEmpty ? nil : $0 }
                ))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }

            if !isSandboxDestination {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Bundle ID")
                            .frame(width: 78, alignment: .leading)
                        TextField(originalBundleID ?? "保持原 Bundle ID", text: Binding(
                            get: { settings.customBundleID ?? "" },
                            set: { settings.customBundleID = $0.isEmpty ? nil : $0 }
                        ))
                        .font(.system(size: 13.5, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }
                    if let origID = originalBundleID, !origID.isEmpty {
                        HStack(spacing: 12) {
                            Button("+ 随机后缀（多开）") {
                                let suffix = String(UUID().uuidString.prefix(4)).lowercased()
                                settings.customBundleID = "\(origID).\(suffix)"
                            }
                            .font(.caption.weight(.medium))
                            if settings.trimmedBundleID != nil {
                                Button("还原") {
                                    settings.customBundleID = nil
                                }
                                .font(.caption.weight(.medium))
                                .foregroundColor(.red)
                            }
                        }
                    }
                }
            }
        } header: {
            Text("应用外观与标识")
        } footer: {
            Text(isSandboxDestination
                 ? "改名会同步写入多语言名称表；改图标会自动清除 CFBundleIconName 防止被 Assets.car 覆盖。沙盒模式不修改 Bundle ID。"
                 : "改名会同步写入多语言名称表；改图标会自动清除 CFBundleIconName 防止被 Assets.car 覆盖。沙盒模式不会修改 Bundle ID。")
        }
    }

    // MARK: - 2. 插件注入

    private var tweaksSection: some View {
        Section {
            Button {
                showTweakImporter = true
            } label: {
                Label("从文件导入插件（.dylib / .deb）", systemImage: "plus.circle.fill")
            }

            ForEach(settings.importedTweakFileURLs, id: \.self) { url in
                HStack {
                    Image(systemName: "doc.badge.gearshape")
                        .foregroundColor(.blue)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(url.lastPathComponent)
                            .font(.system(size: 13.5, weight: .medium))
                            .lineLimit(1)
                        Text(url.pathExtension.lowercased() == "deb" ? "DEB 软件包（安装时自动解压）" : "动态库插件")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button {
                        removeImportedTweak(url)
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .foregroundColor(.red)
                    }
                    .buttonStyle(.plain)
                }
            }

            if !sharedTweaks.isEmpty {
                ForEach(sharedTweaks) { tweak in
                    let isSelected = settings.selectedSharedTweakFileNames.contains(tweak.fileName)
                    Button {
                        if isSelected {
                            settings.selectedSharedTweakFileNames.remove(tweak.fileName)
                        } else {
                            settings.selectedSharedTweakFileNames.insert(tweak.fileName)
                        }
                    } label: {
                        HStack {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(isSelected ? .blue : .secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(tweak.name)
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundColor(.primary)
                                Text("公共插件库 · \(tweak.fileSizeString)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                    }
                }
            }
        } header: {
            Text("插件注入")
        } footer: {
            Text("沙盒模式写入目标 App 的 Tweaks/ 目录；主屏幕签名自动注入 Frameworks 并补齐 CydiaSubstrate 依赖。")
        }
    }

    // MARK: - 3. 扩展组件

    private var extensionsSection: some View {
        Section {
            Picker("扩展处理策略", selection: $extensionSelectionModeTag) {
                Text("安装时默认处理").tag(0)
                Text("保留全部兼容扩展").tag(1)
                Text("逐个选择扩展").tag(2)
                Text("移除全部扩展").tag(3)
            }

            if extensionSelectionModeTag == 2 {
                if isScanningExtensions {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在扫描安装包扩展…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } else if localIPAURL == nil {
                    Text("远程安装包将在下载完成后按默认流程处理扩展；如需逐个指定，请使用本地安装包")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if detectedExtensions.isEmpty {
                    Text("未检测到 PlugIns / Extensions 扩展组件")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(detectedExtensions, id: \.name) { detail in
                        let compatible = isExtensionCompatible(detail)
                        let selected = customSelectedExtensions.contains(detail.name)
                        Button {
                            guard compatible else { return }
                            if selected {
                                customSelectedExtensions.remove(detail.name)
                            } else {
                                customSelectedExtensions.insert(detail.name)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: !compatible ? "nosign" : (selected ? "checkmark.circle.fill" : "circle"))
                                    .foregroundColor(!compatible ? .secondary : (selected ? .blue : .secondary))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(detail.name)
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundColor(compatible ? .primary : .secondary)
                                    Text(extensionSubtitle(detail, compatible: compatible))
                                        .font(.caption2)
                                        .foregroundColor(compatible ? .secondary : .orange)
                                }
                                Spacer()
                            }
                        }
                        .disabled(!compatible)
                    }
                }
            }
        } header: {
            Text("扩展组件（主屏幕签名生效）")
        } footer: {
            Text("提前选定后安装过程不再中途弹窗打断；VPN / Watch 等不兼容扩展会自动跳过。")
        }
    }

    // MARK: - 4. 安装包增强

    private var enhancementsSection: some View {
        Section {
            Toggle(isOn: $settings.enableFileSharing) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("开启「文件」App 访问权限")
                    Text("写入 UIFileSharingEnabled 与原地打开文档权限。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $settings.removeDeviceRestrictions) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("解除设备机型限制")
                    Text("移除 UISupportedDevices，兼容 iPad 或其它机型安装。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            HStack {
                Text("最低系统版本")
                    .frame(width: 96, alignment: .leading)
                TextField("保持默认（如 16.0）", text: Binding(
                    get: { settings.minimumOSVersionOverride ?? "" },
                    set: { settings.minimumOSVersionOverride = $0.isEmpty ? nil : $0 }
                ))
                .keyboardType(.decimalPad)
                .autocorrectionDisabled()
            }

            Toggle(isOn: $settings.removeWatchApp) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("移除 Watch 应用（瘦身）")
                    Text("删除包内 Watch / WatchKit 目录以减小体积。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if !isSandboxDestination {
                Toggle(isOn: $settings.exportOnlyWithoutInstall) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("仅修改并导出已签名 IPA")
                        Text("点击「签名至主屏幕」后仅完成修改签名并弹出分享导出，不写入桌面。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        } header: {
            Text("安装包增强")
        }
    }

    // MARK: - 5. 沙盒专属选项

    private var sandboxSection: some View {
        Section {
            Picker("同包已存在时", selection: $settings.sandboxMode) {
                ForEach(PreInstallSandboxMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }

            Picker("默认启动模式", selection: $settings.sandboxLaunchMode) {
                ForEach(PreInstallSandboxLaunchMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }

            Toggle(isOn: $settings.sandboxEnableJIT) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("默认启用 JIT")
                    Text("安装后自动开启该应用的 JIT 偏好。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $settings.sandboxStripPlugIns) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("安装时移除 PlugIns 扩展")
                    Text("跳过扩展动态库化以加快安装并节省沙盒空间。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text("沙盒容器专属")
        }
    }

    // MARK: - 辅助方法

    private func isExtensionCompatible(_ detail: IPAParserService.IPAExtensionInfo) -> Bool {
        if detail.container == "Extensions" { return false }
        let base = detail.name.lowercased().replacingOccurrences(of: ".appex", with: "")
        let isVPN = base == "gnoixloopbacktunnel"
            || base == "gnoixproxytunnel"
            || detail.extensionPoint == "com.apple.networkextension.packet-tunnel"
            || base.contains("vpn") || base.contains("packet-tunnel") || base.contains("loopback")
        if isVPN && signingRoute == .appleID {
            return false
        }
        return true
    }

    private func extensionSubtitle(_ detail: IPAParserService.IPAExtensionInfo, compatible: Bool) -> String {
        if detail.container == "Extensions" {
            return "Extensions 目录扩展（无法共用主描述文件，自动跳过）"
        }
        if !compatible {
            return "VPN 扩展（当前 Apple ID 通道不支持，自动跳过）"
        }
        guard let point = detail.extensionPoint, !point.isEmpty else {
            return "PlugIns 扩展"
        }
        return point
    }

    private static func downscaleImage(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxSide, size.width > 0, size.height > 0 else { return image }
        let ratio = maxSide / longest
        let targetSize = CGSize(width: floor(size.width * ratio), height: floor(size.height * ratio))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    private func resetAllSettings() {
        settings.cleanupStagedTweaks()
        settings = PreInstallSettings()
        importErrorMessage = nil
        selectedPhotoItem = nil
        cachedCustomIcon = nil
        extensionSelectionModeTag = 0
        customSelectedExtensions = detectedExtensions.isEmpty
            ? []
            : Set(detectedExtensions.filter { isExtensionCompatible($0) }.map(\.name))
    }

    private func syncExtensionModeToBinding() {
        switch extensionSelectionModeTag {
        case 1:
            settings.extensionMode = .keepAllCompatible
        case 2:
            // 空集合（远程未扫描或本地全部取消勾选）回退默认策略，避免静默移除全部扩展
            settings.extensionMode = customSelectedExtensions.isEmpty
                ? .automatic
                : .custom(customSelectedExtensions)
        case 3:
            settings.extensionMode = .removeAll
        default:
            settings.extensionMode = .automatic
        }
    }

    private func handleTweakImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            let fm = FileManager.default
            let stageDir = fm.temporaryDirectory
                .appendingPathComponent("PreInstallTweaks", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
            var skipped: [String] = []
            var replaced: [String] = []
            var failures: [String] = []
            for src in urls {
                let scoped = src.startAccessingSecurityScopedResource()
                defer { if scoped { src.stopAccessingSecurityScopedResource() } }
                let ext = src.pathExtension.lowercased()
                guard ext == "dylib" || ext == "deb" else {
                    skipped.append(src.lastPathComponent)
                    continue
                }
                let dst = stageDir.appendingPathComponent(src.lastPathComponent)
                try? fm.removeItem(at: dst)
                do {
                    try fm.copyItem(at: src, to: dst)
                    // 同名插件替换旧条目，避免静默覆盖造成列表与实际文件不一致
                    let oldEntries = settings.importedTweakFileURLs.filter { $0.lastPathComponent == dst.lastPathComponent }
                    for old in oldEntries where old != dst {
                        try? fm.removeItem(at: old)
                    }
                    settings.importedTweakFileURLs.removeAll { $0.lastPathComponent == dst.lastPathComponent }
                    settings.importedTweakFileURLs.append(dst)
                    if !oldEntries.isEmpty {
                        replaced.append(dst.lastPathComponent)
                    }
                } catch {
                    failures.append("拷贝 \(src.lastPathComponent) 失败：\(error.localizedDescription)")
                }
            }
            var messages: [String] = []
            messages.append(contentsOf: failures)
            if !replaced.isEmpty {
                messages.append("已替换同名插件：\(replaced.joined(separator: "、"))")
            }
            if !skipped.isEmpty {
                messages.append("仅支持 .dylib 或 .deb 文件，已跳过：\(skipped.joined(separator: "、"))")
            }
            if !messages.isEmpty {
                importErrorMessage = messages.joined(separator: "\n")
            }
        case .failure(let error):
            importErrorMessage = error.localizedDescription
        }
    }

    private func removeImportedTweak(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        settings.importedTweakFileURLs.removeAll { $0 == url }
    }
}
