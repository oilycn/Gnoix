import SwiftUI
import GnoixPluginKit
import UIKit

public extension View {
    /// iOS 26+ 启用原生柔和顶部滚动边缘渐进模糊（模糊下边界自然延伸到导航栏标题下方，无硬横线）。
    @ViewBuilder
    func gnoixSoftTopScrollEdge() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }
}

// MARK: - iPad 顶部一体化灵动顶栏 (All-in-One Liquid Top Bar)
public struct GnoixPadTopBar: View {
    @Binding var selectedTab: AppLaunchPage
    let visibleTabs: [AppLaunchPage]
    let customPageName: String
    let hasCustomCert: Bool
    let onSearchTapped: () -> Void
    let onHistoryTapped: () -> Void
    
    @EnvironmentObject var themeManager: ThemeManager
    @ObservedObject private var marketService = IPAMarketService.shared
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @ObservedObject private var autoSignManager = AutoSignManager.shared
    @Namespace private var segmentAnimation
    
    private var hasMarketUpdates: Bool {
        MarketAppInstallHelper.filterAppsWithUpdate(
            from: marketService.apps,
            containerApps: containerManager.installedApps,
            sideloadedApps: autoSignManager.sideloadedApps
        ).count > 0
    }
    
    public var body: some View {
        HStack(spacing: 16) {
            // 1. 左侧上下文按钮
            leadingContextArea
                .frame(width: 140, alignment: .leading)
            
            Spacer(minLength: 8)
            
            // 2. 中间一体化悬浮胶囊分段选择器 (核心高颜值组件)
            centerSegmentedCapsule
                .layoutPriority(1)
            
            Spacer(minLength: 8)
            
            // 3. 右侧上下文操作按钮
            trailingContextArea
                .frame(width: 140, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
        .background {
            ZStack {
                // 自适应高质感毛玻璃
                Rectangle()
                    .fill(.ultraThinMaterial)
                
                // 顶部微妙渐变高光
                LinearGradient(
                    colors: [
                        Color.white.opacity(themeManager.currentTheme == .dark ? 0.06 : 0.4),
                        Color.clear
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .ignoresSafeArea(edges: .top)
        }
    }
    
    // MARK: - 左侧区域组件
    @ViewBuilder
    private var leadingContextArea: some View {
        switch selectedTab {
        case .container:
            Button {
                NotificationCenter.default.post(name: GnoixNavNotification.containerOpenMarket, object: nil)
            } label: {
                HStack(spacing: 6) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "bag.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(themeManager.getAccentColor())
                        
                        if hasMarketUpdates {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 8, height: 8)
                                .offset(x: 4, y: -4)
                        }
                    }
                    Text("应用市场")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(themeManager.getTextColor())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(themeManager.getButtonBackgroundColor().opacity(0.8))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            
        case .video:
            Button {
                NotificationCenter.default.post(name: GnoixNavNotification.videoToggleSidebar, object: nil)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(themeManager.getAccentColor())
                    Text("分类")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(themeManager.getTextColor())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(themeManager.getButtonBackgroundColor().opacity(0.8))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            
        default:
            HStack(spacing: 8) {
                Image("AppIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text("Gnoix")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundColor(themeManager.getTextColor())
            }
        }
    }
    
    // MARK: - 中间一体化悬浮胶囊分段器
    private var centerSegmentedCapsule: some View {
        HStack(spacing: 4) {
            ForEach(visibleTabs) { page in
                let isSelected = (selectedTab == page)
                let title = displayTitle(for: page)
                let iconName = isSelected
                    ? page.selectedIcon(isCustomCert: hasCustomCert)
                    : page.unselectedIcon(isCustomCert: hasCustomCert)
                
                Button {
                    if selectedTab != page {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                            selectedTab = page
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: iconName)
                            .font(.system(size: 14, weight: isSelected ? .semibold : .regular))
                        Text(LocalizedStringKey(title))
                            .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                    }
                    .foregroundColor(isSelected ? .white : themeManager.getTextColor().opacity(0.85))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(themeManager.getAccentColor())
                                .matchedGeometryEffect(id: "padActiveTabPill", in: segmentAnimation)
                                .shadow(color: themeManager.getAccentColor().opacity(0.35), radius: 6, x: 0, y: 2)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background {
            Capsule()
                .fill(themeManager.getCardBackgroundColor().opacity(themeManager.currentTheme == .dark ? 0.6 : 0.75))
                .overlay(
                    Capsule()
                        .stroke(Color.white.opacity(themeManager.currentTheme == .dark ? 0.12 : 0.3), lineWidth: 0.8)
                )
        }
    }
    
    // MARK: - 右侧区域组件
    @ViewBuilder
    private var trailingContextArea: some View {
        HStack(spacing: 12) {
            switch selectedTab {
            case .container:
                // 1. 向导
                Button {
                    NotificationCenter.default.post(name: GnoixNavNotification.containerOpenWizard, object: nil)
                } label: {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.purple)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                
                // 2. 导入菜单
                Menu {
                    Button {
                        NotificationCenter.default.post(name: GnoixNavNotification.containerImportLocalIPA, object: nil)
                    } label: {
                        Label("导入本地 IPA", systemImage: "doc.badge.plus")
                    }
                    Button {
                        NotificationCenter.default.post(name: GnoixNavNotification.containerInstallFromURL, object: nil)
                    } label: {
                        Label("从 URL 下载安装", systemImage: "link.badge.plus")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(themeManager.getAccentColor())
                        .frame(width: 32, height: 32)
                }
                
                // 3. 容器设置
                Button {
                    NotificationCenter.default.post(name: GnoixNavNotification.containerOpenSettings, object: nil)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(themeManager.getSecondaryTextColor())
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                
            case .video:
                Button {
                    NotificationCenter.default.post(name: GnoixNavNotification.videoToggleSection, object: nil)
                } label: {
                    Image(systemName: "tv")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(themeManager.getTextColor())
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                
                Button {
                    onSearchTapped()
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(themeManager.getTextColor())
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                
                Button {
                    onHistoryTapped()
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(themeManager.getTextColor())
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                
            default:
                EmptyView()
            }
        }
    }
    
    private func displayTitle(for page: AppLaunchPage) -> String {
        switch page {
        case .container:
            return hasCustomCert ? "自签" : "容器"
        case .customWeb:
            return customPageName
        default:
            return page.displayName
        }
    }
}

// MARK: - iPhone 底部悬浮灵动胶囊 Dock 栏 (Floating Bottom Island)
public struct GnoixPhoneFloatingTabBar: View {
    @Binding var selectedTab: AppLaunchPage
    let visibleTabs: [AppLaunchPage]
    let customPageName: String
    let hasCustomCert: Bool
    
    @EnvironmentObject var themeManager: ThemeManager
    @Namespace private var phoneSegmentAnimation
    
    public var body: some View {
        HStack(spacing: 2) {
            ForEach(visibleTabs) { page in
                let isSelected = (selectedTab == page)
                let title = displayTitle(for: page)
                let iconName = isSelected
                    ? page.selectedIcon(isCustomCert: hasCustomCert)
                    : page.unselectedIcon(isCustomCert: hasCustomCert)
                
                Button {
                    if selectedTab != page {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) {
                            selectedTab = page
                        }
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: iconName)
                            .font(.system(size: isSelected ? 18 : 17, weight: isSelected ? .semibold : .regular))
                            .scaleEffect(isSelected ? 1.08 : 1.0)
                        
                        Text(LocalizedStringKey(title))
                            .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundColor(isSelected ? themeManager.getAccentColor() : themeManager.getSecondaryTextColor())
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(themeManager.getAccentColor().opacity(0.12))
                                .matchedGeometryEffect(id: "phoneActiveTabPill", in: phoneSegmentAnimation)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background {
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay(
                    Capsule()
                        .stroke(Color.white.opacity(themeManager.currentTheme == .dark ? 0.12 : 0.35), lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(themeManager.currentTheme == .dark ? 0.3 : 0.08), radius: 16, x: 0, y: 6)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }
    
    private func displayTitle(for page: AppLaunchPage) -> String {
        switch page {
        case .container:
            return hasCustomCert ? "自签" : "容器"
        case .customWeb:
            return customPageName
        default:
            return page.displayName
        }
    }
}
