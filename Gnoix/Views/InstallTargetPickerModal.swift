import SwiftUI

/// 统一轻量安装目标选择弹窗 (沙盒容器 vs 签名至主屏幕，全工程复用)
public struct InstallTargetPickerModal: View {
    public let title: String
    public let subtitle: String?
    public let iconImage: UIImage?
    public let iconURL: URL?
    public let onDismiss: () -> Void
    public let onSelectTarget: (MarketInstallDestination) -> Void
    
    @ObservedObject private var autoSign = AutoSignManager.shared
    @State private var selectedOverrideBundleID: String = ""
    @State private var showCustomSignOptions: Bool = false
    @State private var showingNonStandardConfirmModal: Bool = false
    
    public init(
        title: String,
        subtitle: String? = nil,
        iconImage: UIImage? = nil,
        iconURL: URL? = nil,
        onDismiss: @escaping () -> Void,
        onSelectTarget: @escaping (MarketInstallDestination) -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.iconImage = iconImage
        self.iconURL = iconURL
        self.onDismiss = onDismiss
        self.onSelectTarget = onSelectTarget
    }
    
    public var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .center) {
                // 背景暗色全屏遮罩，点击外围优雅收起
                Color.black.opacity(0.42)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onDismiss()
                    }
                
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 16) {
                // 头部应用简要信息
                HStack(spacing: 12) {
                    if let img = iconImage {
                        Image(uiImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                            )
                    } else if let url = iconURL {
                        MarketAppIconView(url: url, size: 44, cornerRadius: 11)
                    } else {
                        ZStack {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                                .frame(width: 44, height: 44)
                            Image(systemName: "cube.transparent")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundColor(.white)
                        }
                    }
                    
                    VStack(alignment: .leading, spacing: 3) {
                        Text(subtitle ?? "选择安装方式")
                            .font(.caption2)
                            .fontWeight(.medium)
                            .foregroundStyle(.secondary)
                        Text(title)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                    }
                    
                    Spacer()
                    
                    Button {
                        autoSign.pendingTargetBundleIDOverride = nil
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.secondary)
                            .padding(7)
                            .background(Color(.tertiarySystemFill))
                            .clipShape(Circle())
                    }
                }
                .padding(.horizontal, 2)
                
                Divider()
                
                // 选项一：安装到沙盒 (仅免费 Apple ID 模式可用，Ad-Hoc 1年证书无法使用沙盒已隐藏)
                if !autoSign.hasCustomCertificate {
                    Button {
                        autoSign.pendingTargetBundleIDOverride = nil
                        onSelectTarget(.sandbox)
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill(LinearGradient(colors: [.purple, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(width: 40, height: 40)
                                Image(systemName: "shippingbox.fill")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundColor(.white)
                            }
                            
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("沙盒容器")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(.primary)
                                    Text("推荐")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundColor(.purple)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.purple.opacity(0.12))
                                        .clipShape(Capsule())
                                }
                                Text("免重签免 JIT · 不占 7 天桌面名额")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.secondary)
                            }
                            
                            Spacer()
                            
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(12)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .stroke(Color.purple.opacity(0.2), lineWidth: 1)
                        )
                    }
                    .buttonStyle(PlainButtonStyle())

                    Text("沙盒模式受 iOS 文件访问隔离限制；App Group 只提供共享目录，不会授予读取其他 App 私有容器的权限。")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                
                // 选项二：自签到系统桌面
                VStack(spacing: 8) {
                    Button {
                        let isHostTarget = IPAParserService.isHostApplication(
                            bundleID: autoSign.pendingInstallLocalMetadata?.bundleID ?? title,
                            appName: title
                        )
                        if isHostTarget && GnoixHostIdentity.isNonStandardIDForNewInstall {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                                showingNonStandardConfirmModal = true
                            }
                        } else {
                            autoSign.pendingTargetBundleIDOverride = selectedOverrideBundleID.isEmpty ? nil : selectedOverrideBundleID
                            onSelectTarget(.springboard)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill(Color.blue.gradient)
                                    .frame(width: 40, height: 40)
                                Image(systemName: "square.grid.2x2.fill")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundColor(.white)
                            }
                            
                            VStack(alignment: .leading, spacing: 2) {
                                Text("签名至主屏幕")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(.primary)
                                Text(selectedOverrideBundleID.isEmpty ? "使用证书自签 · 独立桌面图标" : "借壳安装 · 复用 ID: \(selectedOverrideBundleID)")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(selectedOverrideBundleID.isEmpty ? .secondary : .blue)
                                    .lineLimit(1)
                            }
                            
                            Spacer()
                            
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(12)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                    .buttonStyle(PlainButtonStyle())
                    
                    // 自签自定义选项（免费 Apple ID 模式可用：App Group 开关 & 复用已占用 App ID）
                    if !autoSign.hasCustomCertificate {
                        VStack(spacing: 8) {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showCustomSignOptions.toggle()
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "slider.horizontal.3")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(.blue)
                                    Text("自定义自签选项 (App Group / 借壳 App ID)")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundColor(.primary)
                                    Spacer()
                                    Text(autoSign.config.enableAppGroupsOnSign ? "App Group 开" : "App Group 关")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundColor(autoSign.config.enableAppGroupsOnSign ? .green : .secondary)
                                    Image(systemName: showCustomSignOptions ? "chevron.up" : "chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .background(Color(.secondarySystemGroupedBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                            }
                            .buttonStyle(PlainButtonStyle())
                            
                            if showCustomSignOptions {
                                VStack(spacing: 10) {
                                    // 1. App Group 权限开关
                                    Toggle(isOn: Binding(
                                        get: { autoSign.config.enableAppGroupsOnSign },
                                        set: { newValue in
                                            autoSign.config.enableAppGroupsOnSign = newValue
                                            autoSign.saveConfig()
                                        }
                                    )) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("注入 App Group 共享目录权限")
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundColor(.primary)
                                            Text("兼容 GestaltX / WQFiles 的应用组数据共享；不包含访问其他 App 私有容器的权限")
                                                .font(.system(size: 10.5))
                                                .foregroundColor(.secondary)
                                        }
                                    }
                                    .tint(.blue)
                                    
                                    Divider()
                                    
                                    // 2. 复用已占用 App ID (借壳安装)
                                    HStack(spacing: 8) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("使用 App ID (借壳安装)")
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundColor(.primary)
                                            Text("复用已占用的免费 ID，不消耗本周新名额")
                                                .font(.system(size: 10.5))
                                                .foregroundColor(.secondary)
                                        }
                                        
                                        Spacer()
                                        
                                        Menu {
                                            Button {
                                                selectedOverrideBundleID = ""
                                            } label: {
                                                Label("自动 (使用原包 Bundle ID)", systemImage: selectedOverrideBundleID.isEmpty ? "checkmark" : "sparkles")
                                            }
                                            
                                            let reusableList = autoSign.reusableRegisteredAppIDs
                                            if !reusableList.isEmpty {
                                                Divider()
                                                ForEach(reusableList) { item in
                                                    Button {
                                                        selectedOverrideBundleID = item.bundleIdentifier
                                                    } label: {
                                                        Label("\(item.name) (\(item.bundleIdentifier))", systemImage: selectedOverrideBundleID == item.bundleIdentifier ? "checkmark" : "app.badge")
                                                    }
                                                }
                                            }
                                            
                                            if autoSign.isLoggedInApple {
                                                Divider()
                                                Button {
                                                    Task {
                                                        _ = await autoSign.fetchAccountAppIDs(force: true)
                                                    }
                                                } label: {
                                                    Label("刷新已占用 App ID 列表", systemImage: "arrow.clockwise")
                                                }
                                            }
                                        } label: {
                                            HStack(spacing: 4) {
                                                Text(selectedOverrideBundleID.isEmpty ? "自动" : selectedOverrideBundleID)
                                                    .font(.system(size: 11.5, weight: .medium))
                                                    .foregroundColor(.blue)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                                    .frame(maxWidth: 120, alignment: .trailing)
                                                Image(systemName: "chevron.up.chevron.down")
                                                    .font(.system(size: 9.5, weight: .semibold))
                                                    .foregroundColor(.blue)
                                            }
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 5)
                                            .background(Color.blue.opacity(0.1))
                                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        }
                                    }
                                }
                                .padding(12)
                                .background(Color(.secondarySystemGroupedBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                        }
                    }
                }
                }
                .padding(18)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color(.systemBackground))
                        .shadow(color: Color.black.opacity(0.24), radius: 24, x: 0, y: 10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                        )
                )
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
            .frame(maxWidth: 420, maxHeight: max(320, geo.size.height * 0.82))
            .fixedSize(horizontal: false, vertical: true)
            .onAppear {
                if !autoSign.hasCustomCertificate && autoSign.isLoggedInApple && autoSign.registeredAppIDs.isEmpty {
                    Task {
                        _ = await autoSign.fetchAccountAppIDs()
                    }
                }
            }
        }
        .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
        .overlay {
            if showingNonStandardConfirmModal {
                NonStandardBundleIDConfirmModal(
                    appName: title,
                    currentBundleID: GnoixHostIdentity.currentBundleID,
                    targetBundleID: GnoixHostIdentity.canonicalBundleID ?? "cn.oily.gnoix.<TeamID>",
                    onConfirm: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            showingNonStandardConfirmModal = false
                        }
                        autoSign.pendingTargetBundleIDOverride = selectedOverrideBundleID.isEmpty ? nil : selectedOverrideBundleID
                        onSelectTarget(.springboard)
                    },
                    onCancel: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            showingNonStandardConfirmModal = false
                        }
                    }
                )
                .zIndex(1000)
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
        }
        }
    }
}
