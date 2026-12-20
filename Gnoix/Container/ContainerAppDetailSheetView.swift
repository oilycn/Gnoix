//
//  ContainerAppDetailSheetView.swift
//  Gnoix
//
//  沙盒容器应用的专属详细信息与管理操作面板
//  经过优化重构：结构化分组、核心动作突出、层级清晰、减少视觉杂乱
//

import SwiftUI
import UIKit

public struct ContainerAppDetailSheetView: View {
    public let app: ContainerAppItem
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject var containerManager = GnoixContainerManager.shared
    @ObservedObject var categoryManager = ContainerCategoryManager.shared
    @ObservedObject private var multitaskManager = GnoixMultitaskManager.shared
    
    @State private var showingUninstallConfirm: Bool = false
    @State private var showingResetConfirm: Bool = false
    @State private var copiedFieldName: String? = nil
    @State private var isResigning: Bool = false
    @State private var isCloning: Bool = false
    @State private var showingWebClipSheet: Bool = false
    @State private var showingShortcutExportSheet: Bool = false
    @State private var showingBorrowShellSheet: Bool = false
    @State private var showingTweakSheet: Bool = false
    @State private var showingDataProfilesSheet: Bool = false
    @State private var showingCompatSettingsSheet: Bool = false
    @State private var localAlertMessage: String? = nil
    @State private var showingLocalAlert: Bool = false
    @State private var showingNewCategoryPrompt: Bool = false
    @State private var newCategoryText: String = ""
    @State private var isTechnicalDetailsExpanded: Bool = false
    
    public init(app: ContainerAppItem) {
        self.app = app
    }
    
    // 获取实时的容器应用项 (若被重命名或更新)
    private var currentApp: ContainerAppItem {
        containerManager.installedApps.first(where: { $0.id == app.id }) ?? app
    }
    
    private var isJITOn: Bool {
        currentApp.isJITEnabled
    }
    
    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // MARK: - 1. 顶部 Hero 卡片 (应用基础信息 + 突出启动 CTA)
                    headerHeroCard
                    
                    // MARK: - 2. 快捷与扩展 (插件、桌面入口收归、分身克隆)
                    featuresCard
                    
                    // MARK: - 3. 运行偏好与分类 (JIT模式、窗口模式、分类)
                    preferencesCard
                    
                    // MARK: - 4. 数据与维护 (重签、清缓存、可折叠技术标识)
                    maintenanceCard
                    
                    // MARK: - 5. 卸载操作
                    uninstallButtonCard

                    // MARK: - 6. 容器使用贴士
                    infoTipCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 36)
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle(currentApp.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
                            containerManager.togglePinApp(currentApp)
                        }
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: containerManager.isAppPinned(currentApp) ? "pin.fill" : "pin")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(containerManager.isAppPinned(currentApp) ? .orange : .secondary)
                                .rotationEffect(containerManager.isAppPinned(currentApp) ? .degrees(45) : .degrees(0))
                            Text(containerManager.isAppPinned(currentApp) ? "已置顶" : "置顶")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(containerManager.isAppPinned(currentApp) ? .orange : .secondary)
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        presentationMode.wrappedValue.dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.secondary)
                    }
                }
            }
            // 卸载确认对话框（支持选择保留或同时删除沙盒数据）
            .alert("卸载《\(currentApp.name)》", isPresented: $showingUninstallConfirm) {
                Button("卸载并删除数据", role: .destructive) {
                    GnoixContainerService.shared.deleteApp(currentApp, deleteData: true)
                    presentationMode.wrappedValue.dismiss()
                }
                Button("仅卸载应用（保留数据）") {
                    GnoixContainerService.shared.deleteApp(currentApp, deleteData: false)
                    presentationMode.wrappedValue.dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("请选择是否同时清除该应用的沙盒数据（存档、登录状态与本地缓存）。保留数据后，后续重新安装同款应用将自动继承原数据。")
            }
            // 清理缓存确认对话框
            .alert("清空缓存", isPresented: $showingResetConfirm) {
                Button("清空数据", role: .destructive) {
                    containerManager.resetAppData(currentApp)
                    containerManager.showingAlert = false
                    localAlertMessage = "🎉 已清空《\(currentApp.name)》的所有本地沙盒缓存与偏好数据！"
                    showingLocalAlert = true
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("确定要清空《\(currentApp.name)》的数据与缓存吗？将恢复至首次安装状态。")
            }
            // 新建分类弹窗
            .alert("新建分类", isPresented: $showingNewCategoryPrompt) {
                TextField("输入新分类名称", text: $newCategoryText)
                Button("确定") {
                    let name = newCategoryText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty {
                        categoryManager.addCategory(name)
                        categoryManager.setCategory(name, for: currentApp.id)
                        containerManager.objectWillChange.send()
                        newCategoryText = ""
                    }
                }
                Button("取消", role: .cancel) {
                    newCategoryText = ""
                }
            } message: {
                Text("新建的分类将保存至系统分类库，所有应用均可选择。")
            }
            // 当前详情页顶层专属反馈弹窗
            .alert("操作提示", isPresented: $showingLocalAlert) {
                Button("好的", role: .cancel) {}
            } message: {
                Text(localAlertMessage ?? "")
            }
            // JIT 启动对话框
            .alert("选择启动模式", isPresented: $containerManager.showingJITPrompt, presenting: containerManager.jitPromptApp) { targetApp in
                Button("内置 JIT 启动") {
                    presentationMode.wrappedValue.dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        Task {
                            await GnoixContainerService.shared.launchAppWithInternalJIT(targetApp)
                        }
                    }
                }
                Button("外部 JIT 启动") {
                    presentationMode.wrappedValue.dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        Task {
                            await GnoixContainerService.shared.launchAppWithExternalJIT(targetApp, type: "stikjit")
                        }
                    }
                }
                Button("取消", role: .cancel) {}
            } message: { targetApp in
                Text("应用《\(targetApp.name)》需要 JIT 极速权限。")
            }
            .overlay {
                if isResigning || isCloning {
                    ZStack {
                        Color.black.opacity(0.35).ignoresSafeArea()
                        VStack(spacing: 14) {
                            ProgressView()
                                .scaleEffect(1.2)
                            Text(containerManager.progressText.isEmpty ? (isCloning ? "正在创建分身...\n请稍候..." : "正在重新签名...\n请稍候...") : containerManager.progressText)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(.primary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 20)
                        }
                        .padding(24)
                        .background(Color(UIColor.secondarySystemGroupedBackground))
                        .cornerRadius(16)
                        .shadow(radius: 12)
                    }
                }
            }
            .sheet(isPresented: $showingWebClipSheet) {
                ContainerWebClipSheetView(app: currentApp)
            }
            .sheet(isPresented: $showingShortcutExportSheet) {
                ContainerShortcutExportSheetView(app: currentApp)
            }
            .sheet(isPresented: $showingBorrowShellSheet) {
                ContainerBorrowShellInstallSheetView(app: currentApp)
            }
            .sheet(isPresented: $showingTweakSheet) {
                ContainerTweakManagerView(app: currentApp)
            }
            .sheet(isPresented: $showingDataProfilesSheet) {
                ContainerDataProfilesSheetView(app: currentApp)
            }
            .sheet(isPresented: $showingCompatSettingsSheet) {
                ContainerAppCompatSettingsView(app: currentApp)
            }
        }
    }
    
    // MARK: - 1. 顶部 Hero 卡片 (头部 + 主启动大按钮)
    
    private var headerHeroCard: some View {
        VStack(spacing: 16) {
            // 应用基本信息展示
            HStack(spacing: 14) {
                if let icon = currentApp.iconImage {
                    Image(uiImage: icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 60, height: 60)
                        .cornerRadius(13)
                        .shadow(color: Color.black.opacity(0.08), radius: 6, x: 0, y: 3)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 13)
                            .fill(Color(UIColor.tertiarySystemFill))
                            .frame(width: 60, height: 60)
                        Image(systemName: "shippingbox.fill")
                            .font(.system(size: 26))
                            .foregroundColor(.blue)
                    }
                }
                
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(currentApp.name)
                            .font(.system(size: 18, weight: .bold))
                            .lineLimit(1)
                        
                        if isJITOn {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(.purple)
                        }
                    }
                    
                    HStack(spacing: 6) {
                        Text("v\(currentApp.version.isEmpty ? "1.0" : currentApp.version)")
                            .font(.system(size: 12.5))
                            .foregroundColor(.secondary)
                        
                        Text("•")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary.opacity(0.6))
                        
                        Text(currentApp.sizeString)
                            .font(.system(size: 12.5))
                            .foregroundColor(.secondary)
                        
                        if let cat = currentApp.category, !cat.isEmpty {
                            Text(cat)
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.accentColor.opacity(0.12))
                                .foregroundColor(.accentColor)
                                .clipShape(Capsule())
                        }
                    }
                }
                
                Spacer()
            }
            
            // 核心启动按钮组 (主启动按钮 + 模式选择下拉菜单)
            HStack(spacing: 10) {
                // 主启动按钮 (点击直接运行)
                Button {
                    launchWithDefaultMode()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: currentApp.dataDirectoryError != nil ? "wrench.and.screwdriver.fill" : "play.fill")
                            .font(.system(size: 15, weight: .bold))
                        Text(currentApp.dataDirectoryError == nil ? "启动应用" : "修复数据并启动")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(currentApp.dataDirectoryError == nil ? Color.accentColor : Color.orange)
                    .foregroundColor(.white)
                    .cornerRadius(11)
                }
                
                // 启动方式扩展菜单
                Menu {
                    Button {
                        launchClassicDirect()
                    } label: {
                        Label("标准直接启动", systemImage: "arrow.up.forward.app")
                    }
                    
                    if multitaskManager.isMultitaskSupported {
                        Button {
                            launchInMultitask()
                        } label: {
                            Label("多任务浮窗启动", systemImage: "macwindow.on.rectangle")
                        }
                    }
                    
                    Button {
                        launchWithJIT()
                    } label: {
                        Label("JIT 极速启动", systemImage: "bolt.fill")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .font(.system(size: 26))
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                        .padding(.horizontal, 4)
                }
            }
        }
        .padding(16)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
    
    // MARK: - 2. 功能与扩展卡片 (插件、桌面入口归纳、多开分身)
    
    private var featuresCard: some View {
        VStack(spacing: 0) {
            // 沙盒插件（注入到本应用进程的 .dylib / .deb）
            Button {
                showingTweakSheet = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "syringe.fill")
                        .font(.system(size: 16))
                        .foregroundColor(.purple)
                        .frame(width: 24)
                    
                    Text("沙盒插件")
                        .font(.system(size: 15))
                        .foregroundColor(.primary)
                    
                    Spacer()
                    
                    let total = currentApp.tweaksCount
                    let enabled = currentApp.enabledTweaksCount
                    if total > 0 {
                        Text("\(enabled)/\(total) 已启用")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.secondary)
                    } else {
                        Text("未挂载")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary.opacity(0.8))
                    }
                    
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary.opacity(0.5))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }
            
            Divider().padding(.leading, 52)
            
            // 多数据容器与备份（大号/小号免重复占空间、清空 Keychain、.zip 备份与恢复）
            Button {
                showingDataProfilesSheet = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "cylinder.split.1x2.fill")
                        .font(.system(size: 16))
                        .foregroundColor(.indigo)
                        .frame(width: 24)
                    
                    Text("多数据容器与备份")
                        .font(.system(size: 15))
                        .foregroundColor(.primary)
                    
                    Spacer()
                    
                    Text("多开账号 · Keychain · 导出")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary.opacity(0.5))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }
            
            Divider().padding(.leading, 52)
            
            // 高级兼容与诊断（LC 开关 / 单应用语言 / 插件加载报告 / StikDebug JIT）
            Button {
                showingCompatSettingsSheet = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 16))
                        .foregroundColor(.teal)
                        .frame(width: 24)
                    
                    Text("高级兼容与诊断")
                        .font(.system(size: 15))
                        .foregroundColor(.primary)
                    
                    Spacer()
                    
                    Text("LC 开关 · 语言 · 沙盒插件报告")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary.opacity(0.5))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }
            
            Divider().padding(.leading, 52)
            
            // 添加到主屏幕 (整合成一个整洁入口，支持选择多种方式)
            Menu {
                Button {
                    showingShortcutExportSheet = true
                } label: {
                    Label("快捷指令桌面入口 (减少中转步骤)", systemImage: "arrow.up.forward.app")
                }
                
                Button {
                    showingBorrowShellSheet = true
                } label: {
                    Label("借壳安装至桌面 (原生独立沙盒 · 大运存)", systemImage: "arrow.down.app.fill")
                }
                
                Button {
                    showingWebClipSheet = true
                } label: {
                    Label("WebClip 桌面书签 (描述文件安装)", systemImage: "globe")
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 16))
                        .foregroundColor(.blue)
                        .frame(width: 24)
                    
                    Text("添加到主屏幕")
                        .font(.system(size: 15))
                        .foregroundColor(.primary)
                    
                    Spacer()
                    
                    Text("快捷方式 / 借壳")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary.opacity(0.5))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }
            
            Divider().padding(.leading, 52)
            
            // 创建分身 (克隆应用)
            Button {
                let target = currentApp
                Task {
                    isCloning = true
                    let res = await GnoixContainerService.shared.cloneInstalledApp(target)
                    isCloning = false
                    if res.success {
                        presentationMode.wrappedValue.dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            containerManager.alertMessage = res.message
                            containerManager.showingAlert = true
                        }
                    } else {
                        localAlertMessage = res.message
                        showingLocalAlert = true
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "plus.square.on.square")
                        .font(.system(size: 16))
                        .foregroundColor(.green)
                        .frame(width: 24)
                    
                    Text("创建独立多开分身")
                        .font(.system(size: 15))
                        .foregroundColor(.primary)
                    
                    Spacer()
                    
                    if isCloning {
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
            .disabled(isCloning || isResigning)
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    // MARK: - 3. 运行偏好与分类卡片
    
    private var preferencesCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 分组标题
            Text("运行与分类")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 6)
            
            // 默认 JIT 极速模式 Toggle
            HStack(spacing: 12) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 16))
                    .foregroundColor(.purple)
                    .frame(width: 24)
                
                VStack(alignment: .leading, spacing: 2) {
                    Text("默认 JIT 极速模式")
                        .font(.system(size: 15))
                        .foregroundColor(.primary)
                    Text("适合模拟器、JIT 解释器及大型应用")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                
                Spacer()
                
                Toggle("", isOn: Binding(
                    get: {
                        if let live = containerManager.installedApps.first(where: { $0.id == currentApp.id }) {
                            return live.isJITEnabled
                        }
                        return currentApp.isJITEnabled
                    },
                    set: { newVal in
                        GnoixContainerService.shared.setJITEnabled(newVal, for: currentApp)
                    }
                ))
                .labelsHidden()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            
            Divider().padding(.leading, 52)
            
            // 默认启动窗口模式
            HStack(spacing: 12) {
                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 16))
                    .foregroundColor(.blue)
                    .frame(width: 24)
                
                Text("启动窗口模式")
                    .font(.system(size: 15))
                    .foregroundColor(.primary)
                
                Spacer()
                
                Menu {
                    ForEach(ContainerAppLaunchMode.allCases) { mode in
                        Button {
                            containerManager.setLaunchMode(mode, for: currentApp)
                        } label: {
                            if containerManager.launchMode(for: currentApp) == mode {
                                Label(mode.displayName, systemImage: "checkmark")
                            } else {
                                Text(mode.displayName)
                            }
                        }
                    }
                } label: {
                    let currentMode = containerManager.launchMode(for: currentApp)
                    HStack(spacing: 4) {
                        Text(currentMode.displayName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(currentMode == .followGlobal ? .secondary : .accentColor)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9.5))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.1))
                    .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            
            Divider().padding(.leading, 52)
            
            // 应用所属分类
            HStack(spacing: 12) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 16))
                    .foregroundColor(.orange)
                    .frame(width: 24)
                
                Text("所属分类")
                    .font(.system(size: 15))
                    .foregroundColor(.primary)
                
                Spacer()
                
                Menu {
                    ForEach(categoryManager.categories, id: \.self) { cat in
                        Button {
                            categoryManager.setCategory(cat, for: currentApp.id)
                            containerManager.objectWillChange.send()
                        } label: {
                            if currentApp.category == cat {
                                Label(cat, systemImage: "checkmark")
                            } else {
                                Text(cat)
                            }
                        }
                    }
                    if currentApp.category != nil {
                        Divider()
                        Button(role: .destructive) {
                            categoryManager.setCategory(nil, for: currentApp.id)
                            containerManager.objectWillChange.send()
                        } label: {
                            Label("清除分类", systemImage: "xmark.circle")
                        }
                    }
                    Divider()
                    Button {
                        newCategoryText = ""
                        showingNewCategoryPrompt = true
                    } label: {
                        Label("新建分类...", systemImage: "plus")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(currentApp.category ?? "未分类")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(currentApp.category != nil ? .accentColor : .secondary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9.5))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.1))
                    .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    // MARK: - 4. 数据与维护卡片 (重签、清空缓存、可展开技术信息)
    
    private var maintenanceCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("数据与维护")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 6)
            
            // 重新签名
            Button {
                Task {
                    isResigning = true
                    let res = await GnoixContainerService.shared.resignApp(currentApp)
                    isResigning = false
                    localAlertMessage = res.message
                    showingLocalAlert = true
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "signature")
                        .font(.system(size: 16))
                        .foregroundColor(.blue)
                        .frame(width: 24)
                    
                    Text("重新签名此应用")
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
                .padding(.vertical, 12)
            }
            .disabled(isResigning)
            
            Divider().padding(.leading, 52)
            
            // 清空沙盒缓存
            Button {
                showingResetConfirm = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "trash.slash")
                        .font(.system(size: 16))
                        .foregroundColor(.orange)
                        .frame(width: 24)
                    
                    Text("清空沙盒数据与缓存")
                        .font(.system(size: 15))
                        .foregroundColor(.primary)
                    
                    Spacer()
                    
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary.opacity(0.5))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            
            Divider().padding(.leading, 52)
            
            // 可展开的技术信息折叠栏
            DisclosureGroup(isExpanded: $isTechnicalDetailsExpanded) {
                VStack(spacing: 0) {
                    Divider().padding(.leading, 16)
                    detailRow(title: "Bundle ID", value: currentApp.bundleId, fieldKey: "bundleId", canCopy: true)
                    Divider().padding(.leading, 16)
                    detailRow(title: "沙盒 UUID", value: currentApp.dataUUID, fieldKey: "dataUUID", canCopy: true)
                    Divider().padding(.leading, 16)
                    detailRow(title: "安装时间", value: formattedDate(currentApp.installedDate), fieldKey: "date", canCopy: false)
                    Divider().padding(.leading, 16)
                    detailRow(title: "包物理路径", value: currentApp.appURL.path, fieldKey: "appURL", canCopy: true)
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 16))
                        .foregroundColor(.secondary)
                        .frame(width: 24)
                    
                    Text("技术标识与沙盒路径")
                        .font(.system(size: 15))
                        .foregroundColor(.primary)
                    
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    // MARK: - 5. 卸载操作卡片
    
    private var uninstallButtonCard: some View {
        Button {
            showingUninstallConfirm = true
        } label: {
            HStack(spacing: 8) {
                Spacer()
                Image(systemName: "trash.fill")
                    .font(.system(size: 14))
                Text("卸载应用")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
            }
            .foregroundColor(.red)
            .padding(.vertical, 14)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(14)
        }
    }
    
    // MARK: - 6. 说明贴士
    
    private var infoTipCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lightbulb.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.blue)
                Text("运行提示")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.primary)
            }
            
            Text("• **直接运行**：点击「启动应用」后，App 会无缝切换沙盒并拉起该容器应用。若系统未自动跳转，点击桌面上的 Gnoix 图标即可进入。\n• **返回主界面**：在容器内可通过打开 URL `gnoix://ui` 随时返回 Gnoix 主界面。")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .lineSpacing(3)
        }
        .padding(14)
        .background(Color.blue.opacity(0.06))
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.blue.opacity(0.15), lineWidth: 0.5)
        )
    }
    
    // MARK: - 启动辅助方法
    
    private func launchWithDefaultMode() {
        let target = currentApp
        if target.dataDirectoryError != nil {
            GnoixContainerService.shared.repairContainerDataDirectory(for: target)
            containerManager.showingAlert = false
            localAlertMessage = containerManager.alertMessage
            showingLocalAlert = true
            return
        }
        
        presentationMode.wrappedValue.dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            GnoixContainerService.shared.launchApp(target)
        }
    }
    
    private func launchClassicDirect() {
        let target = currentApp
        if target.dataDirectoryError != nil {
            GnoixContainerService.shared.repairContainerDataDirectory(for: target)
            containerManager.showingAlert = false
            localAlertMessage = containerManager.alertMessage
            showingLocalAlert = true
            return
        }
        presentationMode.wrappedValue.dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            GnoixContainerService.shared.launchApp(target, withJIT: false, forceClassic: true)
        }
    }
    
    private func launchInMultitask() {
        let target = currentApp
        presentationMode.wrappedValue.dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            GnoixContainerService.shared.launchAppInMultitask(target)
        }
    }
    
    private func launchWithJIT() {
        let target = currentApp
        presentationMode.wrappedValue.dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            Task {
                await GnoixContainerService.shared.launchAppWithExternalJIT(target, type: "stikjit")
            }
        }
    }
    
    // 详细信息单行
    private func detailRow(title: String, value: String, fieldKey: String, canCopy: Bool) -> some View {
        Button {
            if canCopy {
                UIPasteboard.general.string = value
                withAnimation {
                    copiedFieldName = fieldKey
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    withAnimation {
                        if copiedFieldName == fieldKey {
                            copiedFieldName = nil
                        }
                    }
                }
            }
        } label: {
            HStack {
                Text(title)
                    .font(.system(size: 13.5))
                    .foregroundColor(.secondary)
                Spacer()
                Text(value)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 180, alignment: .trailing)
                
                if canCopy {
                    Image(systemName: copiedFieldName == fieldKey ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundColor(copiedFieldName == fieldKey ? .green : .secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
    }
    
    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
