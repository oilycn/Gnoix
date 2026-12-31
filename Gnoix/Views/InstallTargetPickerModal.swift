import SwiftUI

/// 统一轻量安装目标选择弹窗 (沙盒容器 vs 签名至主屏幕，全工程复用)
public struct InstallTargetPickerModal: View {
    public let title: String
    public let subtitle: String?
    public let iconImage: UIImage?
    public let iconURL: URL?
    public let appBundleID: String?
    public let onDismiss: () -> Void
    public let onSelectTarget: (MarketInstallDestination) -> Void

    @ObservedObject private var autoSign = AutoSignManager.shared
    @State private var selectedOverrideBundleID: String = ""
    @State private var selectedSigningRoute: SigningRoute = .automatic
    @State private var selectedAppleID: String = ""
    @State private var selectedDestination: MarketInstallDestination = .sandbox
    @State private var installSettings = PreInstallSettings()
    @State private var cachedCustomIcon: UIImage? = nil
    @State private var showingPreInstallSettings: Bool = false
    @State private var showCustomSignOptions: Bool = false
    @State private var showingNonStandardConfirmModal: Bool = false

    // MARK: - 视觉规范

    private let accentBlue = Color(red: 0.094, green: 0.467, blue: 0.949)

    private var optionSurface: Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.115, green: 0.122, blue: 0.145, alpha: 1)
                : UIColor(red: 0.969, green: 0.973, blue: 0.984, alpha: 1)
        })
    }

    private var optionBorder: Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.08)
                : UIColor(red: 0.933, green: 0.941, blue: 0.961, alpha: 1)
        })
    }

    private var closeButtonFill: Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.10)
                : UIColor(red: 0.945, green: 0.953, blue: 0.969, alpha: 1)
        })
    }

    private var routeTrackFill: Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.165, green: 0.176, blue: 0.208, alpha: 1)
                : UIColor(red: 0.914, green: 0.929, blue: 0.957, alpha: 1)
        })
    }

    private var routeSelectedFill: Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.130, green: 0.150, blue: 0.190, alpha: 1)
                : UIColor.white
        })
    }

    private var modalSurface: Color { GnoixDS.cardSurface }

    // MARK: - 状态计算

    private var availableSigningRoutes: [SigningRoute] {
        autoSign.availableSigningRoutes
    }

    private var hasSignedRouteSelection: Bool {
        availableSigningRoutes.contains(selectedSigningRoute)
    }

    private var effectiveSelectedSigningRoute: SigningRoute {
        if hasSignedRouteSelection { return selectedSigningRoute }
        return availableSigningRoutes.first ?? autoSign.defaultSigningRouteForNewInstall
    }

    private var compactSigningRouteSummary: String {
        let route = effectiveSelectedSigningRoute
        if route == .customCertificate {
            return "独立 P12 证书 · 本地 OTA 直装"
        }
        if route == .appleID {
            return "Apple ID 7 天签名 · 需配对与回环"
        }
        return "尚未配置可用签名通道"
    }

    private func commitPendingSigningRoute() {
        let route = effectiveSelectedSigningRoute
        autoSign.pendingInstallSigningRoute = (route == .customCertificate || route == .appleID) ? route : nil
        autoSign.pendingInstallAppleID = (route == .appleID && !selectedAppleID.isEmpty) ? selectedAppleID : nil
    }

    private var normalizedDisplayNameOverride: String? {
        guard let trimmed = installSettings.trimmedDisplayName else { return nil }
        return trimmed == title ? nil : trimmed
    }

    private func cancelAndDismiss() {
        installSettings.cleanupStagedTweaks()
        autoSign.pendingTargetBundleIDOverride = nil
        autoSign.pendingInstallSigningRoute = nil
        autoSign.pendingInstallDisplayName = nil
        autoSign.pendingInstallAppleID = nil
        autoSign.pendingInstallSettings = nil
        onDismiss()
    }

    private func finalizedInstallSettings() -> PreInstallSettings? {
        var settings = installSettings
        settings.customDisplayName = normalizedDisplayNameOverride
        return settings.hasCustomizations ? settings : nil
    }

    private func selectSandbox() {
        autoSign.pendingTargetBundleIDOverride = nil
        autoSign.pendingInstallSigningRoute = nil
        autoSign.pendingInstallDisplayName = normalizedDisplayNameOverride
        autoSign.pendingInstallAppleID = nil
        autoSign.pendingInstallSettings = finalizedInstallSettings()
        onSelectTarget(.sandbox)
    }

    private func selectSpringboard() {
        autoSign.pendingInstallDisplayName = normalizedDisplayNameOverride
        let resolvedBundleIDOverride: String? = {
            if !selectedOverrideBundleID.isEmpty { return selectedOverrideBundleID }
            return installSettings.trimmedBundleID
        }()
        let isHostTarget = IPAParserService.isHostApplication(
            bundleID: autoSign.pendingInstallLocalMetadata?.bundleID ?? title,
            appName: title
        )
        if isHostTarget && GnoixHostIdentity.isNonStandardIDForNewInstall && !installSettings.exportOnlyWithoutInstall {
            commitPendingSigningRoute()
            withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                showingNonStandardConfirmModal = true
            }
        } else {
            autoSign.pendingTargetBundleIDOverride = resolvedBundleIDOverride
            commitPendingSigningRoute()
            autoSign.pendingInstallSettings = finalizedInstallSettings()
            onSelectTarget(.springboard)
        }
    }

    // MARK: - 初始化

    public init(
        title: String,
        subtitle: String? = nil,
        iconImage: UIImage? = nil,
        iconURL: URL? = nil,
        appBundleID: String? = nil,
        onDismiss: @escaping () -> Void,
        onSelectTarget: @escaping (MarketInstallDestination) -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.iconImage = iconImage
        self.iconURL = iconURL
        self.appBundleID = appBundleID
        self.onDismiss = onDismiss
        self.onSelectTarget = onSelectTarget
    }

    // MARK: - 主体

    public var body: some View {
        let maxModalHeight = max(320, UIScreen.main.bounds.height * 0.82)
        ZStack(alignment: .center) {
            // 背景暗色全屏遮罩，点击外围收起
            Color.black.opacity(0.42)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    cancelAndDismiss()
                }

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    headerView

                    // 应用改名统一在「安装设置 → 软件名称」中配置，避免两处重复输入
                    preInstallSettingsEntryRow
                        .padding(.top, 16)

                    Text("选择安装方式")
                        .font(.system(size: 12, weight: .bold))
                        .tracking(0.6)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 3)
                        .padding(.top, 18)
                        .padding(.bottom, 8)

                    // 选项一：安装到沙盒 (直签 / 分发证书模式下不展示沙盒板块)
                    if !autoSign.isAdHocDirectSignMode {
                        sandboxOptionCard
                        sandboxNote
                    }

                    // 选项二：签名至系统桌面
                    springboardOptionCard
                        .padding(.top, autoSign.isAdHocDirectSignMode ? 0 : 12)

                    // 多账号签名选择器（已保存 >= 2 个 Apple ID 且走 Apple ID 通道时展示）
                    if isSpringboardSelected && effectiveSelectedSigningRoute == .appleID && autoSign.savedAppleAccounts.count >= 2 {
                        appleAccountPickerRow
                            .padding(.top, 10)
                    }

                    // 自签自定义选项（Apple ID 7 天签名通道时展示：App Group 开关 & 复用已占用 App ID）
                    if isSpringboardSelected && (effectiveSelectedSigningRoute == .appleID || (!autoSign.isAdHocDirectSignMode && !autoSign.hasCustomCertificate)) {
                        customSignOptionsSection
                            .padding(.top, 10)
                    }

                    confirmInstallButton
                        .padding(.top, 14)
                }
                .padding(.horizontal, 18)
                .padding(.top, 18)
                .padding(.bottom, 17)
                .background(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .fill(modalSurface.shadow(.drop(color: Color.black.opacity(0.18), radius: 14, x: 0, y: 8)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 28, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
                        )
                )
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
            .frame(maxWidth: 420, maxHeight: maxModalHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .onAppear {
            cachedCustomIcon = installSettings.customIconPNGData.flatMap { UIImage(data: $0) }
            selectedSigningRoute = autoSign.defaultSigningRouteForNewInstall
            selectedDestination = autoSign.isAdHocDirectSignMode ? .springboard : .sandbox
            let initialAccount = autoSign.displayedActiveAppleID.trimmingCharacters(in: .whitespacesAndNewlines)
            selectedAppleID = initialAccount.isEmpty ? (autoSign.savedAppleAccounts.first?.email ?? "") : initialAccount
            // 若正在安装宿主 IPA 或已安装的第三方应用，仅在本次弹窗内预选原归属账号与签名通道，绝不改动当前页面账号
            let resolvedBundleID = appBundleID ?? autoSign.pendingInstallLocalMetadata?.bundleID
            let isHostTarget = IPAParserService.isHostApplication(
                bundleID: resolvedBundleID ?? title,
                appName: title
            )
            if isHostTarget,
               autoSign.savedAppleAccounts.count >= 2,
               let hostTeam = SigningEngine.shared.getCurrentAppTeamIdentifier()?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hostTeam.isEmpty,
               let hostOwner = AppleAccountStore.shared.record(forTeamID: hostTeam) {
                selectedAppleID = hostOwner.email
            } else if !isHostTarget,
                      let matched = MarketAppInstallHelper.matchSideloadedApp(
                          bundleID: resolvedBundleID,
                          title: title,
                          sideloadedApps: autoSign.sideloadedApps
                      ) {
                let existingRoute = autoSign.signingRoute(for: matched)
                if availableSigningRoutes.contains(existingRoute) {
                    selectedSigningRoute = existingRoute
                }
                if existingRoute == .appleID && autoSign.savedAppleAccounts.count >= 2 {
                    let owner = autoSign.resolveRenewalOwner(for: matched)
                    if let ownerEmail = owner.email,
                       !ownerEmail.isEmpty,
                       autoSign.savedAppleAccounts.contains(where: { $0.id == ownerEmail.lowercased() }) {
                        selectedAppleID = ownerEmail
                    }
                }
            }
            if autoSign.isAppleIDSigningAvailable && autoSign.isLoggedInApple && autoSign.registeredAppIDs.isEmpty {
                Task {
                    try? await Task.sleep(nanoseconds: 320_000_000)
                    _ = await autoSign.fetchAccountAppIDs()
                }
            }
        }
        .onChange(of: installSettings.customIconPNGData) { newData in
            cachedCustomIcon = newData.flatMap { UIImage(data: $0) }
        }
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
                        let resolvedOverride = !selectedOverrideBundleID.isEmpty ? selectedOverrideBundleID : installSettings.trimmedBundleID
                        autoSign.pendingTargetBundleIDOverride = resolvedOverride
                        commitPendingSigningRoute()
                        autoSign.pendingInstallSettings = finalizedInstallSettings()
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
        .sheet(isPresented: $showingPreInstallSettings) {
            PreInstallSettingsSheetView(
                settings: $installSettings,
                originalAppName: title,
                originalBundleID: autoSign.pendingInstallLocalMetadata?.bundleID,
                originalVersion: autoSign.pendingInstallLocalMetadata?.version,
                originalIcon: iconImage,
                localIPAURL: autoSign.pendingInstallLocalIPA,
                signingRoute: effectiveSelectedSigningRoute,
                isAdHocDirectSignMode: autoSign.isAdHocDirectSignMode,
                destination: autoSign.isAdHocDirectSignMode ? .springboard : selectedDestination
            )
        }
    }

    private var preInstallSettingsEntryRow: some View {
        let badges = installSettings.summaryBadges(for: autoSign.isAdHocDirectSignMode)
        return Button {
            showingPreInstallSettings = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(accentBlue)
                Text("安装设置")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                Spacer(minLength: 4)
                if badges.isEmpty {
                    Text("图标 · 插件 · 扩展 · 权限")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                } else {
                    Text(badges.prefix(3).joined(separator: " · ") + (badges.count > 3 ? " +\(badges.count - 3)" : ""))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(accentBlue)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(optionSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(badges.isEmpty ? optionBorder : accentBlue.opacity(0.35), lineWidth: 1)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(GnoixPressButtonStyle())
    }

    // MARK: - 头部

    private var headerView: some View {
        HStack(spacing: 12) {
            appIconView

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(subtitle ?? "选择安装方式")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                cancelAndDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.secondary)
                    .frame(width: 31, height: 31)
                    .background(Circle().fill(closeButtonFill))
                    .contentShape(Circle())
            }
            .buttonStyle(GnoixPressButtonStyle())
            .accessibilityLabel("关闭")
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private var appIconView: some View {
        if let customImg = cachedCustomIcon {
            Image(uiImage: customImg)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
        } else if let img = iconImage {
            Image(uiImage: img)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
        } else if let url = iconURL {
            MarketAppIconView(url: url, size: 48, cornerRadius: 14)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.30, green: 0.55, blue: 1.0), Color(red: 0.08, green: 0.37, blue: 0.87)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 48, height: 48)
                Image(systemName: "cube.transparent")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundColor(.white)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
            )
        }
    }

    // MARK: - 沙盒容器

    private var isSandboxSelected: Bool {
        !autoSign.isAdHocDirectSignMode && selectedDestination == .sandbox
    }

    private var isSpringboardSelected: Bool {
        autoSign.isAdHocDirectSignMode || selectedDestination == .springboard
    }

    private func destinationSelectionMark(_ selected: Bool) -> some View {
        ZStack {
            Circle()
                .fill(selected ? accentBlue : Color.clear)
            Circle()
                .strokeBorder(
                    selected ? accentBlue : Color(UIColor.tertiaryLabel).opacity(0.55),
                    lineWidth: 1.5
                )
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(.white)
            }
        }
        .frame(width: 18, height: 18)
    }

    private var confirmInstallButton: some View {
        let isSandbox = isSandboxSelected
        let label: String = {
            if isSandbox { return "安装到沙盒容器" }
            if installSettings.exportOnlyWithoutInstall { return "修改签名并导出 IPA" }
            return "签名至主屏幕"
        }()
        return Button {
            if isSandbox {
                selectSandbox()
            } else {
                selectSpringboard()
            }
        } label: {
            Text(label)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(accentBlue)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(GnoixPressButtonStyle())
    }

    private var sandboxOptionCard: some View {
        Button {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                selectedDestination = .sandbox
            }
        } label: {
            HStack(spacing: 12) {
                optionIcon(
                    systemName: "shippingbox.fill",
                    colors: [
                        Color(red: 0.424, green: 0.388, blue: 1.0),
                        Color(red: 0.243, green: 0.451, blue: 1.0)
                    ]
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text("沙盒容器")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(.primary)
                        Text("推荐")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(accentBlue)
                            .padding(.horizontal, 7)
                            .frame(height: 18)
                            .background(Capsule().fill(accentBlue.opacity(0.10)))
                    }
                    Text("免重签免 JIT · 不占 7 天桌面名额")
                        .font(.system(size: 11.8))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                destinationSelectionMark(isSandboxSelected)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(GnoixPressButtonStyle())
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(optionSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(isSandboxSelected ? accentBlue.opacity(0.55) : optionBorder, lineWidth: isSandboxSelected ? 1.4 : 1)
                )
        )
    }

    private var sandboxNote: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Color(UIColor.tertiaryLabel))
                .padding(.top, 1)
            Text("沙盒模式受 iOS 文件隔离限制，App Group 仅共享目录，无法读取其它 App 私有容器。")
                .font(.system(size: 10.6))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
        .padding(.top, 7)
    }

    // MARK: - 签名至主屏幕

    private var springboardOptionCard: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                    selectedDestination = .springboard
                }
            } label: {
                HStack(spacing: 12) {
                    optionIcon(
                        systemName: "square.grid.2x2.fill",
                        colors: [
                            Color(red: 0.16, green: 0.57, blue: 1.0),
                            Color(red: 0.05, green: 0.39, blue: 0.85)
                        ]
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        Text(installSettings.exportOnlyWithoutInstall ? "修改签名并导出 IPA" : "签名至主屏幕")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(.primary)
                        Text(installSettings.exportOnlyWithoutInstall
                             ? "仅按安装设置修改并签名导出 · 不写入桌面"
                             : (selectedOverrideBundleID.isEmpty
                                ? (installSettings.trimmedBundleID.map { "自定义 ID: \($0)" } ?? compactSigningRouteSummary)
                                : "借壳安装 · 复用 ID: \(selectedOverrideBundleID)"))
                            .font(.system(size: 11.8))
                            .foregroundColor((selectedOverrideBundleID.isEmpty && installSettings.trimmedBundleID == nil && !installSettings.exportOnlyWithoutInstall) ? .secondary : accentBlue)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }

                    Spacer(minLength: 4)

                    destinationSelectionMark(isSpringboardSelected)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(GnoixPressButtonStyle())

            if availableSigningRoutes.count > 1 && isSpringboardSelected {
                signingRoutePanel
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(optionSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(isSpringboardSelected ? accentBlue.opacity(0.55) : optionBorder, lineWidth: isSpringboardSelected ? 1.4 : 1)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var signingRoutePanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(optionBorder)
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(accentBlue)
                    Text("本次签名方式")
                        .font(.system(size: 11.3, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 2)
                .padding(.top, 3)

                HStack(spacing: 5) {
                    ForEach(availableSigningRoutes) { route in
                        signingRouteOption(route)
                    }
                }
                .padding(4)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(routeTrackFill)
                )
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 12)
        }
    }

    private func signingRouteOption(_ route: SigningRoute) -> some View {
        let isSelected = effectiveSelectedSigningRoute == route
        return Button {
            withAnimation(GnoixDS.select) {
                selectedSigningRoute = route
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: route == .customCertificate ? "key.fill" : "apple.logo")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(isSelected ? accentBlue : Color(UIColor.secondaryLabel))
                    Text(route.shortTitle)
                        .font(.system(size: 12.3, weight: .bold))
                        .foregroundColor(isSelected ? .primary : Color(UIColor.secondaryLabel))
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    ZStack {
                        Circle()
                            .fill(isSelected ? accentBlue : Color.clear)
                        Circle()
                            .strokeBorder(
                                isSelected ? accentBlue : Color(UIColor.tertiaryLabel).opacity(0.55),
                                lineWidth: 1.5
                            )
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.white)
                        }
                    }
                    .frame(width: 15, height: 15)
                }

                Text(route == .customCertificate ? "本地 OTA 直装" : "7 天 · 配对直装")
                    .font(.system(size: 10.2, weight: .medium))
                    .foregroundColor(isSelected ? .secondary : Color(UIColor.tertiaryLabel))
                    .lineLimit(1)
                    .minimumScaleFactor(0.92)
            }
            .padding(.vertical, 8)
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                    .fill(isSelected ? routeSelectedFill : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                    .strokeBorder(isSelected ? accentBlue.opacity(0.55) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - 多账号签名选择

    private var appleAccountPickerRow: some View {
        let currentPageEmail = autoSign.displayedActiveAppleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeEmail = selectedAppleID.isEmpty ? currentPageEmail : selectedAppleID
        let activeTint = activeEmail.isEmpty ? accentBlue : AppleAccountPalette.tintColor(forEmail: activeEmail)
        let isTemporarySwitch = !activeEmail.isEmpty
            && !currentPageEmail.isEmpty
            && activeEmail.caseInsensitiveCompare(currentPageEmail) != .orderedSame
        let activeSummary = autoSign.savedAppleAccounts.first { $0.id == activeEmail.lowercased() }
        let quotaBadge: String? = {
            if let used = activeSummary?.appIDUsedCount, let maxQ = activeSummary?.appIDMaxQuantity, maxQ > 0 {
                return "\(used)/\(maxQ)"
            }
            if !isTemporarySwitch {
                return "\(autoSign.effectiveUsedAppIDQuota)/\(autoSign.effectiveMaxAppIDQuota)"
            }
            return nil
        }()
        let installedByEmail: [String: Int] = {
            var map: [String: Int] = [:]
            for app in autoSign.sideloadedApps where !app.isInactive && autoSign.signingRoute(for: app) == .appleID {
                if let owner = (autoSign.resolveOwningAccountEmail(for: app) ?? app.signedAppleID)?
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   !owner.isEmpty {
                    map[owner, default: 0] += 1
                }
            }
            return map
        }()
        let activeInstalledCount = installedByEmail[activeEmail.lowercased()] ?? 0

        return HStack(spacing: 9) {
            ZStack {
                Circle()
                    .fill(activeTint.opacity(0.16))
                    .frame(width: 24, height: 24)
                Text(activeSummary?.initialLetter ?? "A")
                    .font(.system(size: 11.5, weight: .bold, design: .rounded))
                    .foregroundColor(activeTint)
            }

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 5) {
                    Text("签名账号")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.primary)
                    if isTemporarySwitch {
                        Text("仅本次")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(accentBlue)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(accentBlue.opacity(0.12)))
                    }
                }
                Text("已装 \(activeInstalledCount) 个桌面应用")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            Spacer(minLength: 4)

            Menu {
                ForEach(autoSign.savedAppleAccounts) { acct in
                    let isSelected = acct.id == activeEmail.lowercased()
                    let count = installedByEmail[acct.id] ?? 0
                    let label: String = {
                        var parts = [acct.email, "\(count)个应用"]
                        if let u = acct.appIDUsedCount, let m = acct.appIDMaxQuantity, m > 0 {
                            parts.append("ID \(u)/\(m)")
                        }
                        return parts.joined(separator: " · ")
                    }()
                    Button {
                        if !isSelected {
                            selectedAppleID = acct.email
                            selectedOverrideBundleID = ""
                        }
                    } label: {
                        if isSelected {
                            Label(label, systemImage: "checkmark")
                        } else {
                            Text(label)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(activeEmail.isEmpty ? "选择账号" : (activeSummary?.shortName ?? activeEmail))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let quotaBadge {
                        Text(quotaBadge)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(.purple)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.purple.opacity(0.10)))
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                .foregroundColor(.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(Color(UIColor.secondarySystemGroupedBackground))
                        .overlay(Capsule().strokeBorder(optionBorder, lineWidth: 0.7))
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(optionSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(optionBorder, lineWidth: 0.7)
                )
        )
    }

    // MARK: - 高级自签选项

    private var customSignOptionsSection: some View {
        VStack(spacing: 8) {
            Button {
                withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                    showCustomSignOptions.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(accentBlue)
                    Text("高级自签选项")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.secondary)
                    Spacer(minLength: 4)
                    Text(autoSign.config.enableAppGroupsOnSign ? "App Group 开" : "App Group 关")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(autoSign.config.enableAppGroupsOnSign ? .green : .secondary)
                    Image(systemName: showCustomSignOptions ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(GnoixPressButtonStyle())
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(optionSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(optionBorder, lineWidth: 1)
                    )
            )

            if showCustomSignOptions {
                expandedCustomSignOptions
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var expandedCustomSignOptions: some View {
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
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(accentBlue)

            Rectangle()
                .fill(optionBorder)
                .frame(height: 1)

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

                Spacer(minLength: 4)

                Menu {
                    Button {
                        selectedOverrideBundleID = ""
                    } label: {
                        Label("自动 (使用原包 Bundle ID)", systemImage: selectedOverrideBundleID.isEmpty ? "checkmark" : "sparkles")
                    }

                    let isSameAsPageAccount = selectedAppleID.isEmpty
                        || autoSign.displayedActiveAppleID.isEmpty
                        || selectedAppleID.caseInsensitiveCompare(autoSign.displayedActiveAppleID) == .orderedSame
                    if isSameAsPageAccount {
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
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(selectedOverrideBundleID.isEmpty ? "自动" : selectedOverrideBundleID)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(accentBlue)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 120, alignment: .trailing)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(accentBlue)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.blue.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            if !selectedAppleID.isEmpty
                && !autoSign.displayedActiveAppleID.isEmpty
                && selectedAppleID.caseInsensitiveCompare(autoSign.displayedActiveAppleID) != .orderedSame {
                Text("已临时切换安装账号，将自动按所选账号匹配 App ID")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(optionSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(optionBorder, lineWidth: 1)
                )
        )
    }

    // MARK: - 通用小组件

    private func optionIcon(systemName: String, colors: [Color]) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: colors,
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 42, height: 42)
            Image(systemName: systemName)
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(.white)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.8)
        )
        .shadow(color: Color.blue.opacity(0.16), radius: 5, x: 0, y: 3)
    }

    private var chevronView: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundColor(Color(UIColor.tertiaryLabel))
            .frame(width: 14, height: 18)
    }
}
