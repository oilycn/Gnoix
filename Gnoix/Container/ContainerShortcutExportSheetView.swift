//
//  ContainerShortcutExportSheetView.swift
//  Gnoix
//
//  官方快捷指令添加助手 (真正 0 跳转、0 浏览器、秒进沙盒原生大运存)
//

import SwiftUI
import UIKit
import Photos

public struct ContainerShortcutExportSheetView: View {
    @Environment(\.dismiss) private var dismiss
    public let app: ContainerAppItem
    
    @State private var hasCopiedLink: Bool = false
    @State private var hasSavedIcon: Bool = false
    @State private var alertMessage: String? = nil
    @State private var showAlert: Bool = false
    
    public init(app: ContainerAppItem) {
        self.app = app
    }
    
    /// 单开客态里跑的是 LiveContainerMain 纯净壳，宿主 Swift 代码不存在；
    /// 只有 livecontainer-launch 这个 host 会被内置 guest hook 接管并直接切换应用。
    /// host 侧 handleLaunchURL 同样认识它（folder-name 优先），所以两端通用。
    private var launchURLString: String {
        var components = URLComponents()
        components.scheme = "gnoix"
        components.host = "livecontainer-launch"
        components.queryItems = [
            URLQueryItem(name: "folder-name", value: app.folderName),
            URLQueryItem(name: "bundle-name", value: app.folderName),
            URLQueryItem(name: "container-folder-name", value: app.dataUUID),
            URLQueryItem(name: "bundle-id", value: app.bundleId),
            URLQueryItem(name: "name", value: app.name)
        ]
        return components.url?.absoluteString ?? "gnoix://livecontainer-launch?folder-name=\(app.folderName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? app.folderName)"
    }
    
    public var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    // 1. 顶部 Hero 卡片
                    headerHeroCard
                    
                    // 2. 核心准备工具栏 (复制链接 + 保存图标)
                    preparationToolsCard
                    
                    // 3. 一键打开快捷指令主按钮
                    openShortcutsButton
                    
                    // 4. 极速 3 步操作图文指引
                    stepGuideCard
                    
                    // 5. 技术优势说明
                    advantagesCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 20)
            }
            .background(Color(UIColor.systemGroupedBackground))
            .navigationTitle("添加快捷指令到桌面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
            .alert("提示", isPresented: $showAlert) {
                Button("确定", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }
    
    // MARK: - 1. 顶部 Hero 卡片
    private var headerHeroCard: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                if let icon = app.iconImage {
                    Image(uiImage: icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 64, height: 64)
                        .cornerRadius(14)
                        .shadow(color: Color.black.opacity(0.12), radius: 6, x: 0, y: 3)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14)
                            .fill(LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 64, height: 64)
                        Text(String(app.name.prefix(1)))
                            .font(.system(size: 28, weight: .bold))
                            .foregroundColor(.white)
                    }
                }
                
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(app.name)
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        
                        Text("桌面快捷指令直达")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.blue)
                            .clipShape(Capsule())
                    }
                    
                    Text("快捷指令直达沙盒 · 可用内存由设备和 iOS 动态分配")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.secondary)
                    
                    Text("完全不占用 3 个免费 App 安装槽位")
                        .font(.system(size: 11))
                        .foregroundColor(.green)
                }
                
                Spacer()
            }
            
            Divider().padding(.vertical, 2)
            
            Text("使用 iOS 快捷指令创建桌面入口，减少 WebClip 经浏览器打开的中转步骤。启动速度和跳转行为仍受 iOS 版本及系统状态影响。")
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
                .lineSpacing(3)
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    // MARK: - 2. 准备工具卡片 (一键保存图标 + 一键复制链接)
    private var preparationToolsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("第一步：一键准备应用资产")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.primary)
            
            VStack(spacing: 10) {
                // 1. 保存高清原版图标
                Button {
                    saveIconToPhotos()
                } label: {
                    HStack {
                        Image(systemName: hasSavedIcon ? "checkmark.circle.fill" : "photo.on.rectangle.angled")
                            .font(.system(size: 16))
                            .foregroundColor(hasSavedIcon ? .green : .blue)
                        
                        VStack(alignment: .leading, spacing: 2) {
                            Text(hasSavedIcon ? "✅ 高清图标已保存到系统相册" : "一键保存高清图标至相册")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundColor(.primary)
                            Text("添加桌面时可直接从相册挑选原版高清图标")
                                .font(.system(size: 10.5))
                                .foregroundColor(.secondary)
                        }
                        
                        Spacer()
                        
                        Text(hasSavedIcon ? "已保存" : "保存")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(hasSavedIcon ? .green : .blue)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(hasSavedIcon ? Color.green.opacity(0.12) : Color.blue.opacity(0.12))
                            .cornerRadius(8)
                    }
                    .padding(12)
                    .background(Color(UIColor.tertiarySystemFill).opacity(0.6))
                    .cornerRadius(10)
                }
                .buttonStyle(.plain)
                
                // 2. 复制直达 Scheme
                Button {
                    copyLaunchURL()
                } label: {
                    HStack {
                        Image(systemName: hasCopiedLink ? "checkmark.circle.fill" : "link.badge.plus")
                            .font(.system(size: 16))
                            .foregroundColor(hasCopiedLink ? .green : .purple)
                        
                        VStack(alignment: .leading, spacing: 2) {
                            Text(hasCopiedLink ? "✅ 直达链接已复制到剪贴板" : "一键复制专属直达 URL")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundColor(.primary)
                            Text(launchURLString)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        
                        Spacer()
                        
                        Text(hasCopiedLink ? "已复制" : "复制")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(hasCopiedLink ? .green : .purple)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(hasCopiedLink ? Color.green.opacity(0.12) : Color.purple.opacity(0.12))
                            .cornerRadius(8)
                    }
                    .padding(12)
                    .background(Color(UIColor.tertiarySystemFill).opacity(0.6))
                    .cornerRadius(10)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    // MARK: - 3. 一键打开快捷指令 App 按钮
    private var openShortcutsButton: some View {
        Button {
            openShortcutsApp()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.up.forward.app.fill")
                    .font(.system(size: 16, weight: .semibold))
                Text("打开系统「快捷指令」App 立即添加")
                    .font(.system(size: 15, weight: .semibold))
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(LinearGradient(colors: [.blue, .purple], startPoint: .leading, endPoint: .trailing))
            .cornerRadius(12)
            .shadow(color: Color.blue.opacity(0.25), radius: 6, x: 0, y: 3)
        }
    }
    
    // MARK: - 4. 极速 3 步操作指引卡片
    private var stepGuideCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("极简 3 步完成主屏幕配置")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.primary)

            stepRow(
                step: "1",
                title: "新建并添加「打开 URL」操作",
                desc: "在快捷指令中点击右上角「+」，搜索并添加「打开 URL」，将上面复制的链接粘贴进去。"
            )
            
            stepRow(
                step: "2",
                title: "选择「添加到主屏幕」",
                desc: "轻点顶部的指令名称下拉菜单或底部分享按钮，选择「添加到主屏幕」。"
            )
            
            stepRow(
                step: "3",
                title: "设置名称与原版图标",
                desc: "输入《\(app.name)》，轻点左侧图标选择「选取照片」，挑选刚才保存的高清图标点击「添加」即可！"
            )
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    private func stepRow(step: String, title: String, desc: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.blue.opacity(0.12))
                    .frame(width: 24, height: 24)
                Text(step)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.blue)
            }
            .padding(.top, 1)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                Text(desc)
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .lineSpacing(2)
            }
        }
    }
    
    // MARK: - 5. 技术优势对比卡片
    private var advantagesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.orange)
                Text("为什么强烈推荐官方快捷指令方式？")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.primary)
            }
            
            Text("• **真正的 0 跳转**：iOS 16.4+ 优化了主屏幕快捷指令执行管道，点击直接由系统底层打开应用，**绝不会像 WebClip 那样弹开 Safari 窗口**。\n• **全额物理大运存**：直接唤醒 Gnoix 主进程全屏进入单应用模式，独占 **4GB~8GB** 物理设备运存。\n• **名额零消耗**：无论在桌面上添加多少款沙盒应用，均完全不计入免费 Apple ID 每周 10 个名额或设备 3 个槽位！")
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
                .lineSpacing(3)
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    // MARK: - 交互操作
    private func copyLaunchURL() {
        UIPasteboard.general.string = launchURLString
        withAnimation {
            hasCopiedLink = true
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    
    private func saveIconToPhotos() {
        guard let image = app.iconImage ?? UIImage(named: "AppIcon") else {
            alertMessage = "未读取到应用图标"
            showAlert = true
            return
        }
        
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            DispatchQueue.main.async {
                if status == .authorized || status == .limited {
                    UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
                    withAnimation {
                        self.hasSavedIcon = true
                    }
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } else {
                    self.alertMessage = "请前往系统设置允许 Gnoix 写入照片权限，以便将图标保存到相册。"
                    self.showAlert = true
                }
            }
        }
    }
    
    private func openShortcutsApp() {
        // 先确保链接已进入剪贴板
        copyLaunchURL()
        
        let shortcutURLs = [
            URL(string: "shortcuts://create-shortcut"),
            URL(string: "shortcuts://")
        ].compactMap { $0 }
        
        for url in shortcutURLs {
            if UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url)
                return
            }
        }
        
        alertMessage = "未检测到系统「快捷指令」App，请确认是否已安装。"
        showAlert = true
    }
}
