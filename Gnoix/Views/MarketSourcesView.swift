import SwiftUI

/// 商店应用源管理视图 (仿 AltStore / SideStore 风格)
struct MarketSourcesView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var sourceManager = MarketSourceManager.shared
    @ObservedObject private var marketService = IPAMarketService.shared
    
    @State private var showingAddSheet = false
    @State private var inputSourceURL = ""
    @State private var isVerifying = false
    @State private var addingSourceURL: String? = nil
    @State private var errorMessage: String? = nil
    @State private var showSuccessToast = false
    @State private var toastIsError = false
    @State private var toastMessage = ""
    
    var body: some View {
        NavigationStack {
            List {
                // 顶部说明
                headerSection
                
                // 源列表
                sourcesSection
                
                // 推荐源快捷添加
                recommendedSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("应用源管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        Task {
                            await sourceManager.refreshAllAltStoreSources()
                            await marketService.reload(sourceID: marketService.selectedSourceID)
                            showToast("所有源已同步至最新")
                        }
                    } label: {
                        if sourceManager.isSyncing {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(sourceManager.isSyncing)
                }
                
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            inputSourceURL = ""
                            errorMessage = nil
                            showingAddSheet = true
                        } label: {
                            Image(systemName: "plus")
                                .fontWeight(.semibold)
                        }
                        
                        Button("完成") {
                            dismiss()
                        }
                        .fontWeight(.medium)
                    }
                }
            }
            .sheet(isPresented: $showingAddSheet) {
                addSourceSheet
            }
            .overlay(alignment: .top) {
                if showSuccessToast {
                    HStack(spacing: 8) {
                        Image(systemName: toastIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundColor(toastIsError ? .yellow : .green)
                        Text(toastMessage)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(.white)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.88))
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.2), radius: 8, x: 0, y: 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .padding(.top, 16)
                    .padding(.horizontal, 20)
                    .zIndex(100)
                }
            }
        }
    }
    
    // MARK: - 头部说明
    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .foregroundColor(.purple)
                        .font(.system(size: 15))
                    Text("第三方社区应用源标准")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.primary)
                }
                Text("Gnoix 支持订阅任意符合社区开放标准的第三方应用源。添加后即可在应用市场中联合浏览、搜索并一键安装到沙盒或桌面。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineSpacing(3)
            }
            .padding(.vertical, 4)
        }
    }
    
    // MARK: - 源列表
    private var sourcesSection: some View {
        Section("已订阅的应用源 (\(sourceManager.sources.count))") {
            ForEach(sourceManager.sources) { source in
                HStack(spacing: 12) {
                    // 源图标
                    AsyncImage(url: URL(string: source.iconURLString ?? "")) { phase in
                        if let img = phase.image {
                            img.resizable().aspectRatio(contentMode: .fit)
                        } else {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(source.isBuiltin ? Color.purple.opacity(0.15) : Color.blue.opacity(0.15))
                                Image(systemName: source.isBuiltin ? "cube.box.fill" : "globe")
                                    .font(.system(size: 16))
                                    .foregroundColor(source.isBuiltin ? .purple : .blue)
                            }
                        }
                    }
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .shadow(color: .black.opacity(0.04), radius: 2, x: 0, y: 1)
                    
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(source.name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.primary)
                            
                            if source.isBuiltin {
                                Text("内置")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundColor(.purple)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.purple.opacity(0.12))
                                    .clipShape(Capsule())
                            }
                        }
                        
                        Text(source.urlString)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        
                        if let err = source.syncError {
                            Text(err)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.red)
                        } else if source.appsCount > 0 {
                            Text("\(source.appsCount) 个应用")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    Spacer()
                    
                    // 启用/停用开关
                    Toggle("", isOn: Binding(
                        get: { source.isEnabled },
                        set: { _ in
                            sourceManager.toggleSourceEnabled(id: source.id)
                            if marketService.selectedSourceID == source.id {
                                marketService.selectedSourceID = "all"
                            }
                            Task {
                                await marketService.reload(sourceID: marketService.selectedSourceID)
                            }
                        }
                    ))
                    .labelsHidden()
                }
                .padding(.vertical, 2)
            }
            .onDelete { indexSet in
                for index in indexSet {
                    let src = sourceManager.sources[index]
                    if !src.isBuiltin {
                        sourceManager.deleteSource(id: src.id)
                    }
                }
                Task {
                    await marketService.reload(sourceID: marketService.selectedSourceID)
                }
            }
        }
    }
    
    // MARK: - 常用推荐源
    private var recommendedSection: some View {
        Section("热门推荐源") {
            ForEach(sourceManager.recommendedSources) { item in
                let normItem = sourceManager.normalizeSourceURL(item.url).lowercased()
                let isAdded = sourceManager.sources.contains(where: {
                    sourceManager.normalizeSourceURL($0.urlString).lowercased() == normItem
                })
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(Color.indigo.opacity(0.12))
                            .frame(width: 36, height: 36)
                        Image(systemName: item.icon)
                            .font(.system(size: 15))
                            .foregroundColor(.indigo)
                    }
                    
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.primary)
                        Text(item.desc)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    
                    Spacer()
                    
                    if isAdded {
                        Text("已添加")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color(.tertiarySystemFill))
                            .clipShape(Capsule())
                    } else {
                        let isAddingThis = addingSourceURL == item.url
                        Button {
                            addSourceFromURL(item.url)
                        } label: {
                            HStack(spacing: 4) {
                                if isAddingThis {
                                    ProgressView()
                                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                        .scaleEffect(0.65)
                                    Text("添加中")
                                } else {
                                    Text("添加")
                                }
                            }
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, isAddingThis ? 10 : 12)
                            .padding(.vertical, 5)
                            .background(isAddingThis ? Color.purple.opacity(0.7) : Color.purple)
                            .clipShape(Capsule())
                        }
                        .disabled(addingSourceURL != nil)
                    }
                }
                .padding(.vertical, 3)
            }
        }
    }
    
    // MARK: - 添加源弹窗 Sheet
    private var addSourceSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("输入或粘贴源地址 (https://... 或 source.json)", text: $inputSourceURL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                } header: {
                    Text("源地址")
                } footer: {
                    Text("支持社区标准应用源及 HiWiki (git.hiwiki.org) 开源精选实时源。")
                }
                
                if let err = errorMessage {
                    Section {
                        Text(err)
                            .font(.system(size: 12))
                            .foregroundColor(.red)
                    }
                }
                
                Section {
                    Button {
                        if let clip = UIPasteboard.general.string, !clip.isEmpty {
                            inputSourceURL = clip
                        }
                    } label: {
                        HStack {
                            Image(systemName: "doc.on.clipboard")
                            Text("粘贴剪贴板链接")
                        }
                    }
                }
            }
            .navigationTitle("添加应用源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        showingAddSheet = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        addSourceFromURL(inputSourceURL)
                    } label: {
                        if isVerifying {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Text("添加并验证")
                                .fontWeight(.bold)
                        }
                    }
                    .disabled(inputSourceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isVerifying)
                }
            }
        }
        .presentationDetents([.medium])
    }
    
    private func addSourceFromURL(_ urlStr: String) {
        let clean = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        
        addingSourceURL = clean
        isVerifying = true
        errorMessage = nil
        
        Task {
            do {
                let newSource = try await sourceManager.addSource(urlString: clean)
                await MainActor.run {
                    self.addingSourceURL = nil
                    self.isVerifying = false
                    self.showingAddSheet = false
                }
                await marketService.reload(sourceID: marketService.selectedSourceID)
                let gen = UINotificationFeedbackGenerator()
                gen.prepare()
                gen.notificationOccurred(.success)
                showToast("成功添加《\(newSource.name)》，收录 \(newSource.appsCount) 个应用！", isError: false)
            } catch {
                await MainActor.run {
                    self.addingSourceURL = nil
                    self.isVerifying = false
                    self.errorMessage = "添加失败：\(error.localizedDescription)"
                }
                let gen = UINotificationFeedbackGenerator()
                gen.prepare()
                gen.notificationOccurred(.error)
                showToast("添加失败：\(error.localizedDescription)", isError: true)
            }
        }
    }
    
    private func showToast(_ msg: String, isError: Bool = false) {
        toastMessage = msg
        toastIsError = isError
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            showSuccessToast = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (isError ? 3.5 : 2.5)) {
            withAnimation(.easeInOut(duration: 0.25)) {
                showSuccessToast = false
            }
        }
    }
}
