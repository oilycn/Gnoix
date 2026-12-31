//
//  ContainerTweakManagerView.swift
//  Gnoix
//
//  沙盒插件 (Dylib / Tweak) 注入与管理面板：仅作用于单个沙盒应用
//

import SwiftUI
import UniformTypeIdentifiers

public struct ContainerTweakManagerView: View {
    public let app: ContainerAppItem
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject var containerManager = GnoixContainerManager.shared
    
    @State private var tweaks: [ContainerTweakItem] = []
    @State private var sharedTweaks: [ContainerTweakItem] = []
    @State private var embeddedTweaks: [ContainerTweakItem] = []
    @State private var isImporting: Bool = false
    @State private var importStatusText: String = ""
    @State private var showingCleanConfirm: Bool = false
    @State private var showingMCPSheet: Bool = false
    @State private var tweakToDelete: ContainerTweakItem? = nil
    @State private var alertTitle: String = "提示"
    @State private var alertMessage: String? = nil
    @State private var showingAlert: Bool = false
    
    public init(app: ContainerAppItem) {
        self.app = app
    }
    
    public var body: some View {
        NavigationStack {
            ZStack {
                Color(UIColor.systemGroupedBackground).ignoresSafeArea()
                
                ScrollView {
                    VStack(spacing: 16) {
                        // 1. 顶部机制与安全防闪退说明卡片
                        tweakInfoCard

                        // 1.5 公共沙盒插件库（选中后对该应用生效）
                        sharedTweaksSectionCard

                        // 1.8 应用内置插件（从 .app 主二进制与 Frameworks 自动识别）
                        if !embeddedTweaks.isEmpty {
                            embeddedTweaksSectionCard
                        }
                        
                        // 2. 统计与快捷批量控制栏 (当有插件时显示)
                        if !tweaks.isEmpty {
                            quickActionBar
                        }
                        
                        // 3. 插件列表 / 空态卡片
                        if tweaks.isEmpty {
                            emptyStateCard
                        } else {
                            tweaksListCard
                        }
                        
                        // 4. 清空所有插件危险操作区
                        if !tweaks.isEmpty {
                            cleanAllButtonCard
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)
                    .padding(.bottom, 36)
                }
                
                // 导入与签名加载遮罩
                if isImporting {
                    ZStack {
                        Color.black.opacity(0.35).ignoresSafeArea()
                        VStack(spacing: 14) {
                            ProgressView()
                                .scaleEffect(1.2)
                            Text(importStatusText.isEmpty ? "正在导入并签名插件..." : importStatusText)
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
            .navigationTitle("沙盒插件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        presentationMode.wrappedValue.dismiss()
                    } label: {
                        Text("完成")
                            .font(.system(size: 16, weight: .semibold))
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            showingMCPSheet = true
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "cpu")
                                    .font(.system(size: 13, weight: .bold))
                                Text("AI 调试")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundColor(.teal)
                        }
                        
                        Button {
                            pickAndImportTweaks()
                        } label: {
                            Label("导入沙盒插件", systemImage: "plus.circle.fill")
                                .font(.system(size: 15))
                        }
                    }
                }
            }
            .sheet(isPresented: $showingMCPSheet) {
                GnoixMCPHostSheetContainer()
            }
            .alert("清空所有沙盒插件", isPresented: $showingCleanConfirm) {
                Button("清空全部", role: .destructive) {
                    performCleanAllTweaks()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("确定要清空为《\(app.name)》注入的所有沙盒插件吗？该应用将恢复原生启动。")
            }
            .alert(alertTitle, isPresented: $showingAlert) {
                Button("好的", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
            .onAppear {
                reloadTweaks()
            }
        }
    }
    
    // MARK: - 1. 顶部机制与安全防闪退说明卡片
    
    private var tweakInfoCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "syringe.fill")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.purple)
                Text("沙盒注入")
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                Text("仅本应用")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.purple)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.purple.opacity(0.12))
                    .clipShape(Capsule())
            }
            
            Text("把 .dylib / .deb（或含 .dylib 的 .zip 包）注入《\(app.name)》的客态进程，启动时动态挂载，无需修改安装包。仅影响本应用，重启该应用后生效。")
                .font(.system(size: 12.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            
            Divider()
            
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 13))
                    .foregroundColor(.orange)
                    .padding(.top, 1)
                Text("提示：若插件疑似导致闪退，可先关闭对应开关并重新启动应用；若问题仍在，请查看崩溃日志或停用最近添加的其他插件。")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    // MARK: - 2. 快捷批量控制栏
    
    private var quickActionBar: some View {
        HStack {
            let enabledCount = tweaks.filter { $0.isEnabled }.count
            Text("已载入 \(tweaks.count) 个沙盒插件 (已启用 \(enabledCount))")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.secondary)
            
            Spacer()
            
            Button {
                toggleAllTweaks(enable: true)
            } label: {
                Text("全开")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.12))
                    .foregroundColor(.accentColor)
                    .cornerRadius(6)
            }
            
            Button {
                toggleAllTweaks(enable: false)
            } label: {
                Text("全关")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.12))
                    .foregroundColor(.secondary)
                    .cornerRadius(6)
            }
        }
        .padding(.horizontal, 4)
    }
    
    // MARK: - 3. 插件列表卡片
    
    private var tweaksListCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(tweaks.enumerated()), id: \.element.id) { index, tweak in
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(tweak.isEnabled ? Color.blue.opacity(0.12) : Color(UIColor.tertiarySystemFill))
                            .frame(width: 40, height: 40)
                        Image(systemName: tweak.isEnabled ? "puzzlepiece.fill" : "puzzlepiece")
                            .font(.system(size: 18))
                            .foregroundColor(tweak.isEnabled ? .blue : .secondary)
                    }
                    
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tweak.name)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        
                        HStack(spacing: 6) {
                            Text(tweak.fileSizeString)
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                            
                            Text("•")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                            
                            Text(tweak.fileName)
                                .font(.system(size: 11))
                                .foregroundColor(.secondary.opacity(0.8))
                                .lineLimit(1)
                        }
                    }
                    
                    Spacer()
                    
                    Toggle("", isOn: Binding(
                        get: { tweak.isEnabled },
                        set: { newValue in
                            handleToggle(tweak: tweak, isEnabled: newValue)
                        }
                    ))
                    .labelsHidden()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        performDeleteTweak(tweak)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
                
                if index < tweaks.count - 1 {
                    Divider().padding(.leading, 66)
                }
            }
        }
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    // MARK: - 3. 空态展示卡片
    
    private var emptyStateCard: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(Color.blue.opacity(0.1))
                    .frame(width: 72, height: 72)
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 32))
                    .foregroundColor(.blue)
            }
            .padding(.top, 12)
            
            VStack(spacing: 6) {
                Text("暂未挂载沙盒插件")
                    .font(.system(size: 16, weight: .bold))
                Text("点击右上角或下方按钮，从文件或网盘导入 .dylib 动态库或 .deb 越狱插件包。插件只会注入本应用，不会影响 Gnoix 宿主。")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            
            Button {
                pickAndImportTweaks()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .bold))
                    Text("导入沙盒插件")
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 24)
                .padding(.vertical, 11)
                .background(Color.accentColor)
                .cornerRadius(12)
            }
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    // MARK: - 4. 清空全部插件卡片
    
    private var cleanAllButtonCard: some View {
        Button {
            showingCleanConfirm = true
        } label: {
            HStack {
                Spacer()
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .semibold))
                Text("清空全部沙盒插件")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
            }
            .foregroundColor(.red)
            .padding(.vertical, 13)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(12)
        }
    }
    
    // MARK: - 操作逻辑
    
    private func reloadTweaks() {
        self.tweaks = containerManager.getTweaks(for: app)
        self.sharedTweaks = containerManager.getSharedTweaks()
        self.embeddedTweaks = containerManager.getEmbeddedTweaks(for: app, forceRefresh: true)
    }

    private var embeddedTweaksSectionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("应用内置 Dylib", systemImage: "shippingbox.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.purple)
                Spacer()
                let enabledCount = embeddedTweaks.filter { $0.isEnabled }.count
                Text("已启用 \(enabledCount)/\(embeddedTweaks.count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
            }

            Text("检测到安装包内自带的已注入动态库，可直接开关控制（关闭时会自动转为弱引用，重新开启即可恢复）。")
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 0) {
                ForEach(Array(embeddedTweaks.enumerated()), id: \.element.id) { index, tweak in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(tweak.name)
                                    .font(.system(size: 14.5, weight: .medium))
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Text("内置")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundColor(.purple)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Color.purple.opacity(0.14))
                                    .clipShape(Capsule())
                            }
                            Text("\(tweak.fileName) · \(tweak.fileSizeString)")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { tweak.isEnabled },
                            set: { newValue in
                                handleToggleEmbedded(tweak: tweak, isEnabled: newValue)
                            }
                        ))
                        .labelsHidden()
                        .tint(.purple)
                    }
                    .padding(.vertical, 8)
                    if index < embeddedTweaks.count - 1 {
                        Divider()
                    }
                }
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    private func handleToggleEmbedded(tweak: ContainerTweakItem, isEnabled: Bool) {
        do {
            try containerManager.toggleEmbeddedTweak(tweak, isEnabled: isEnabled, for: app)
            reloadTweaks()
        } catch {
            alertTitle = "操作失败"
            alertMessage = error.localizedDescription
            showingAlert = true
        }
    }

    private var sharedTweaksSectionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("公共沙盒插件库", systemImage: "tray.full.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.indigo)
                Spacer()
                let enabledCount = sharedTweaks.filter { containerManager.isSharedTweakEnabled($0, for: app) }.count
                Text(sharedTweaks.isEmpty ? "暂无" : "已启用 \(enabledCount)/\(sharedTweaks.count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
            }

            if sharedTweaks.isEmpty {
                Text("公共沙盒插件库为空。可在「容器/自签 → 沙盒设置 → 扩展与插件 → 公共沙盒插件库」中添加，添加后即可在任意沙盒应用内勾选启用。")
                    .font(.system(size: 12.5))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(sharedTweaks.enumerated()), id: \.element.id) { index, tweak in
                        let isGlobal = containerManager.isSharedTweakAppliedToAllApps(tweak)
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(tweak.name)
                                        .font(.system(size: 14.5, weight: .medium))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    if isGlobal {
                                        Text("全局已启用")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundColor(.green)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(Color.green.opacity(0.14))
                                            .clipShape(Capsule())
                                    }
                                }
                                Text("\(tweak.fileName) · \(tweak.fileSizeString)")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { containerManager.isSharedTweakEnabled(tweak, for: app) },
                                set: { enabled in
                                    containerManager.setSharedTweak(tweak, enabled: enabled, for: app)
                                    reloadTweaks()
                                }
                            ))
                            .labelsHidden()
                            .tint(isGlobal ? .green : .indigo)
                            .disabled(isGlobal)
                        }
                        .padding(.vertical, 8)
                        if index < sharedTweaks.count - 1 {
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }
    
    private func handleToggle(tweak: ContainerTweakItem, isEnabled: Bool) {
        do {
            try containerManager.toggleTweak(tweak, isEnabled: isEnabled, for: app)
            reloadTweaks()
        } catch {
            alertTitle = "操作失败"
            alertMessage = error.localizedDescription
            showingAlert = true
        }
    }
    
    private func toggleAllTweaks(enable: Bool) {
        for tweak in tweaks {
            if tweak.isEnabled != enable {
                try? containerManager.toggleTweak(tweak, isEnabled: enable, for: app)
            }
        }
        reloadTweaks()
    }
    
    private func performDeleteTweak(_ tweak: ContainerTweakItem) {
        do {
            try containerManager.deleteTweak(tweak, for: app)
            reloadTweaks()
        } catch {
            alertTitle = "删除失败"
            alertMessage = error.localizedDescription
            showingAlert = true
        }
    }
    
    private func performCleanAllTweaks() {
        do {
            try containerManager.cleanAllTweaks(for: app)
            reloadTweaks()
            GnoixToastCenter.shared.showSuccess(
                "已彻底移除《\(app.name)》注入的所有沙盒插件动态库。",
                title: "已清空"
            )
        } catch {
            alertTitle = "清空失败"
            alertMessage = error.localizedDescription
            showingAlert = true
        }
    }
    
    private func pickAndImportTweaks() {
        let tweakTypes = [
            UTType("com.apple.mach-o-dylib"),
            UTType(filenameExtension: "dylib"),
            UTType("org.debian.deb-archive"),
            UTType(filenameExtension: "deb"),
            UTType.zip
        ].compactMap { $0 }
        DocumentPickerHelper.pickMultipleDocuments(contentTypes: tweakTypes, asCopy: true) { urls in
            handleFileImport(result: .success(urls))
        }
    }

    private func handleFileImport(result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            
            // 立即在当前主线程/同步上下文将外部（如 iCloud / 文件 App）选择的文件安全拷贝到沙盒临时目录
            let fm = FileManager.default
            let tempImportsDir = fm.temporaryDirectory.appendingPathComponent("TweakImports", isDirectory: true)
            try? fm.createDirectory(at: tempImportsDir, withIntermediateDirectories: true)
            
            var localStagedURLs: [URL] = []
            for url in urls {
                let shouldStop = url.startAccessingSecurityScopedResource()
                defer {
                    if shouldStop { url.stopAccessingSecurityScopedResource() }
                }
                
                let localTarget = tempImportsDir.appendingPathComponent(url.lastPathComponent)
                try? fm.removeItem(at: localTarget)
                
                do {
                    try fm.copyItem(at: url, to: localTarget)
                    localStagedURLs.append(localTarget)
                    NSLog("[ContainerTweakManager] 📥 已安全转存插件文件至本地沙盒临时目录: %@", localTarget.path)
                } catch {
                    NSLog("[ContainerTweakManager] ⚠️ 转存文件失败，尝试使用原路径: %@", error.localizedDescription)
                    localStagedURLs.append(url)
                }
            }
            
            Task {
                await MainActor.run {
                    self.isImporting = true
                    self.importStatusText = "正在解析并注入插件..."
                }
                
                var successNames: [String] = []
                var failedMessages: [String] = []
                
                for url in localStagedURLs {
                    do {
                        let names = try await containerManager.importTweak(from: url, for: app)
                        successNames.append(contentsOf: names)
                    } catch {
                        NSLog("[ContainerTweakManager] ❌ 导入插件失败: %@", error.localizedDescription)
                        failedMessages.append("《\(url.lastPathComponent)》: \(error.localizedDescription)")
                    }
                    if url.path.contains("TweakImports") {
                        try? fm.removeItem(at: url)
                    }
                }
                
                await MainActor.run {
                    self.isImporting = false
                    self.reloadTweaks()
                    
                    if !failedMessages.isEmpty {
                        self.alertTitle = successNames.isEmpty ? "导入失败" : "部分导入完成"
                        let successInfo = successNames.isEmpty ? "" : "成功注入: \(successNames.joined(separator: ", "))\n\n"
                        self.alertMessage = "\(successInfo)失败原因:\n\(failedMessages.joined(separator: "\n"))"
                        self.showingAlert = true
                    } else if !successNames.isEmpty {
                        GnoixToastCenter.shared.showSuccess(
                            "已为《\(app.name)》导入 \(successNames.count) 个沙盒插件：\n\(successNames.joined(separator: ", "))\n\n请重新启动该应用以加载插件。若应用无法启动，请关闭最近导入的插件后重试。",
                            title: "导入成功"
                        )
                    }
                }
            }
        case .failure(let error):
            alertTitle = "导入取消或失败"
            alertMessage = error.localizedDescription
            showingAlert = true
        }
    }
}
