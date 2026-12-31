import SwiftUI

/// 商店应用源管理视图（统一 GnoixDS 通透玻璃卡片语言）
struct MarketSourcesView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var sourceManager = MarketSourceManager.shared
    @ObservedObject private var marketService = IPAMarketService.shared
    @ObservedObject private var ghSubscriptions = GitHubRepoSubscriptionManager.shared

    @State private var showingAddSheet = false
    @State private var showingGitHubSubscriptions = false
    @State private var inputSourceURL = ""
    @State private var isVerifying = false
    @State private var addingSourceURL: String? = nil
    @State private var errorMessage: String? = nil
    @State private var sourcePendingDelete: MarketSource? = nil

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    headerCard
                    sourcesSection
                    recommendedSection
                    Spacer(minLength: 24)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
            }
            .gnoixAmbientBackground(tint: .cyan)
            .navigationTitle("应用源管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        Task {
                            await sourceManager.refreshAllAltStoreSources()
                            await marketService.reload(sourceID: marketService.selectedSourceID)
                            GnoixToastCenter.shared.showSuccess("所有源已同步至最新", title: "同步完成")
                        }
                    } label: {
                        if sourceManager.isSyncing {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 14.5, weight: .semibold))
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
                                .font(.system(size: 15, weight: .semibold))
                        }

                        Button("完成") {
                            dismiss()
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
            .sheet(isPresented: $showingAddSheet) {
                addSourceSheet
            }
            .sheet(isPresented: $showingGitHubSubscriptions) {
                GitHubSubscriptionsView()
            }
            .confirmationDialog(
                "删除应用源《\(sourcePendingDelete?.name ?? "")》？",
                isPresented: Binding(
                    get: { sourcePendingDelete != nil },
                    set: { if !$0 { sourcePendingDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let src = sourcePendingDelete {
                    Button("删除应用源", role: .destructive) {
                        sourcePendingDelete = nil
                        sourceManager.deleteSource(id: src.id)
                        if marketService.selectedSourceID == src.id {
                            marketService.selectedSourceID = "all"
                        }
                        Task {
                            await marketService.reload(sourceID: marketService.selectedSourceID)
                        }
                        GnoixToastCenter.shared.showNotice("已删除应用源《\(src.name)》", title: "已删除")
                    }
                }
                Button("取消", role: .cancel) {
                    sourcePendingDelete = nil
                }
            } message: {
                Text("删除后该源下的应用将不再出现在商店列表中，可随时重新添加。")
            }
        }
        .presentationDragIndicator(.visible)
    }

    // MARK: - 头部说明卡片
    private var headerCard: some View {
        HStack(alignment: .top, spacing: 12) {
            GnoixSoftIconBadge(
                icon: "square.stack.3d.up.fill",
                colors: [Color.accentColor, Color.cyan],
                size: 38,
                iconSize: 16,
                cornerRadius: 11
            )

            VStack(alignment: .leading, spacing: 4) {
                Text("第三方社区应用源标准")
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundColor(.primary)
                Text("Gnoix 支持订阅任意符合社区开放标准的第三方应用源。添加后即可在商店中联合浏览、搜索并一键安装到沙盒或桌面。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineSpacing(2.5)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .gnoixCard(radius: 16)
    }

    // MARK: - 已订阅源列表
    private var sourcesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            GnoixSectionHeader("已订阅的应用源", subtitle: "\(sourceManager.sources.count) 个")
                .padding(.horizontal, 2)

            VStack(spacing: 0) {
                ForEach(Array(sourceManager.sources.enumerated()), id: \.element.id) { index, source in
                    sourceRow(source)
                        .contextMenu {
                            if source.type == .github {
                                Button {
                                    showingGitHubSubscriptions = true
                                } label: {
                                    Label("管理 GitHub 订阅", systemImage: "bookmark")
                                }
                            }
                            if !source.isBuiltin {
                                Button(role: .destructive) {
                                    sourcePendingDelete = source
                                } label: {
                                    Label("删除应用源", systemImage: "trash")
                                }
                            }
                        }

                    if index < sourceManager.sources.count - 1 {
                        Divider()
                            .padding(.leading, 64)
                            .opacity(0.65)
                    }
                }
            }
            .gnoixCard(radius: 16)
        }
    }

    private func sourceRow(_ source: MarketSource) -> some View {
        HStack(spacing: 12) {
            sourceIcon(for: source)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(source.name)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    if source.isBuiltin {
                        Text("内置")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Color.accentColor.opacity(0.12))
                            .clipShape(Capsule())
                    }
                }

                if source.type == .github {
                    Text(ghSubscriptions.subscriptions.isEmpty
                         ? "尚未订阅仓库，在商店搜索 GitHub 仓库即可收藏"
                         : "已订阅 \(ghSubscriptions.subscriptions.count) 个仓库 · 自动检查 Release 更新")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                } else {
                    Text(source.urlString)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if let err = source.syncError {
                    Text(err)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.red)
                        .lineLimit(1)
                } else if source.appsCount > 0 {
                    Text("\(source.appsCount) 个应用")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.secondary)
                }
            }

            Spacer(minLength: 4)

            if source.type == .github {
                Button("管理") {
                    showingGitHubSubscriptions = true
                }
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.accentColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(Capsule())
                .buttonStyle(GnoixPressButtonStyle())
            } else if !source.isBuiltin {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    sourcePendingDelete = source
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(.red.opacity(0.8))
                        .frame(width: 28, height: 28)
                        .background(Color.red.opacity(0.10))
                        .clipShape(Circle())
                }
                .buttonStyle(GnoixPressButtonStyle())
                .accessibilityLabel("删除应用源 \(source.name)")
            }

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
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
    }

    @ViewBuilder
    private func sourceIcon(for source: MarketSource) -> some View {
        if source.type == .github {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.20, green: 0.22, blue: 0.28),
                                Color(red: 0.11, green: 0.12, blue: 0.15)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
            }
            .frame(width: 40, height: 40)
        } else if let raw = source.iconURLString, let url = URL(string: raw), !raw.isEmpty {
            MarketAppIconView(url: url, size: 40, cornerRadius: 11)
        } else {
            GnoixSoftIconBadge(
                icon: source.isBuiltin ? "cube.box.fill" : "globe",
                color: .accentColor,
                size: 40,
                iconSize: 16,
                cornerRadius: 11,
                isSoftTint: true
            )
        }
    }

    // MARK: - 常用推荐源
    private var recommendedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            GnoixSectionHeader("热门推荐源")
                .padding(.horizontal, 2)

            VStack(spacing: 0) {
                ForEach(Array(sourceManager.recommendedSources.enumerated()), id: \.element.id) { index, item in
                    let normItem = sourceManager.normalizeSourceURL(item.url).lowercased()
                    let isAdded = sourceManager.sources.contains(where: {
                        sourceManager.normalizeSourceURL($0.urlString).lowercased() == normItem
                    })

                    HStack(spacing: 12) {
                        GnoixSoftIconBadge(
                            icon: item.icon,
                            color: .accentColor,
                            size: 38,
                            iconSize: 15,
                            cornerRadius: 11,
                            isSoftTint: true
                        )

                        VStack(alignment: .leading, spacing: 2.5) {
                            Text(item.name)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Text(item.desc)
                                .font(.system(size: 11.2))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        if isAdded {
                            Text("已添加")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5.5)
                                .background(GnoixDS.elevatedFill)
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
                                .padding(.horizontal, isAddingThis ? 10 : 14)
                                .padding(.vertical, 6)
                                .background(isAddingThis ? Color.accentColor.opacity(0.7) : Color.accentColor)
                                .clipShape(Capsule())
                            }
                            .buttonStyle(GnoixPressButtonStyle())
                            .disabled(addingSourceURL != nil)
                        }
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 11)

                    if index < sourceManager.recommendedSources.count - 1 {
                        Divider()
                            .padding(.leading, 63)
                            .opacity(0.65)
                    }
                }
            }
            .gnoixCard(radius: 16)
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
        .presentationDragIndicator(.visible)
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
                GnoixToastCenter.shared.showSuccess(
                    "已添加《\(newSource.name)》，收录 \(newSource.appsCount) 个应用",
                    title: "添加成功"
                )
            } catch {
                await MainActor.run {
                    self.addingSourceURL = nil
                    self.isVerifying = false
                    self.errorMessage = "添加失败：\(error.localizedDescription)"
                }
                let gen = UINotificationFeedbackGenerator()
                gen.prepare()
                gen.notificationOccurred(.error)
                GnoixToastCenter.shared.showNotice(
                    "添加失败：\(error.localizedDescription)",
                    title: "添加失败"
                )
            }
        }
    }
}
