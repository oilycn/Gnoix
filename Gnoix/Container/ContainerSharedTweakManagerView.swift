//
//  ContainerSharedTweakManagerView.swift
//  Gnoix
//
//  公共沙盒插件库管理界面：统一导入 .dylib / .deb / .zip，可在任意沙盒中按需选中启用
//

import SwiftUI
import UniformTypeIdentifiers

public struct ContainerSharedTweakManagerView: View {
    @ObservedObject private var containerManager = GnoixContainerManager.shared
    @State private var sharedTweaks: [ContainerTweakItem] = []
    @State private var isImporting = false
    @State private var importStatusText = ""
    @State private var showingCleanConfirm = false
    @State private var showingMCPSheet = false
    @State private var pendingDeleteTweak: ContainerTweakItem?
    @State private var alertTitle = "提示"
    @State private var alertMessage: String? = nil
    @State private var showingAlert = false

    public init() {}

    public var body: some View {
        ZStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("公共沙盒插件库", systemImage: "tray.full.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.primary)
                        Text("这里存放的沙盒插件（.dylib / .deb / .zip）只保存一份并自动签名；开启「适用所有应用」后会注入全部沙盒应用，也可在单个应用的「沙盒插件」中按需勾选。它们只作用于沙盒应用，不会影响 Gnoix 宿主。")
                            .font(.system(size: 12.5))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    if sharedTweaks.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "tray")
                                .font(.system(size: 28))
                                .foregroundColor(.secondary.opacity(0.6))
                            Text("暂无公共沙盒插件")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(.secondary)
                            Button {
                                pickAndImportTweaks()
                            } label: {
                                Label("导入沙盒插件", systemImage: "plus.circle.fill")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .padding(.top, 4)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                    } else {
                        ForEach(sharedTweaks) { tweak in
                            let appliedToAll = containerManager.isSharedTweakAppliedToAllApps(tweak)
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 12) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(appliedToAll ? Color.green.opacity(0.16) : Color.indigo.opacity(0.14))
                                            .frame(width: 34, height: 34)
                                        Image(systemName: "puzzlepiece.extension.fill")
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundColor(appliedToAll ? .green : .indigo)
                                    }

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(tweak.name)
                                                .font(.system(size: 15, weight: .medium))
                                                .foregroundColor(.primary)
                                                .lineLimit(1)
                                            if appliedToAll {
                                                Text("全部应用")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundColor(.green)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.green.opacity(0.14))
                                                    .clipShape(Capsule())
                                            }
                                        }
                                        HStack(spacing: 6) {
                                            Text(tweak.fileName)
                                            Text("·")
                                            Text(tweak.fileSizeString)
                                        }
                                        .font(.system(size: 11.5))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                    }

                                    Spacer()

                                    Button(role: .destructive) {
                                        pendingDeleteTweak = tweak
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 14))
                                            .foregroundColor(.red)
                                    }
                                    .buttonStyle(.borderless)
                                }

                                Toggle(isOn: Binding(
                                    get: { containerManager.isSharedTweakAppliedToAllApps(tweak) },
                                    set: { enabled in
                                        containerManager.setSharedTweakAppliedToAllApps(tweak, enabled: enabled)
                                    }
                                )) {
                                    Label("适用所有应用", systemImage: "square.grid.2x2.fill")
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundColor(.secondary)
                                }
                                .tint(.green)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                } header: {
                    Text("已添加公共沙盒插件 (\(sharedTweaks.count))")
                }

                if !sharedTweaks.isEmpty {
                    Section {
                        Button(role: .destructive) {
                            showingCleanConfirm = true
                        } label: {
                            Label("清空公共沙盒插件库", systemImage: "trash.fill")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)

            if isImporting {
                Color.black.opacity(0.32).ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView()
                        .scaleEffect(1.15)
                    Text(importStatusText.isEmpty ? "正在导入并签名沙盒插件..." : importStatusText)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.primary)
                        .multilineTextAlignment(.center)
                }
                .padding(22)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(14)
            }
        }
        .navigationTitle("公共沙盒插件库")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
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
                        Label("导入", systemImage: "plus")
                    }
                }
            }
        }
        .sheet(isPresented: $showingMCPSheet) {
            GnoixMCPHostSheetContainer()
        }
        .alert("清空公共沙盒插件库", isPresented: $showingCleanConfirm) {
            Button("清空全部", role: .destructive) {
                do {
                    try containerManager.cleanAllSharedTweaks()
                    reloadSharedTweaks()
                } catch {
                    alertTitle = "清空失败"
                    alertMessage = error.localizedDescription
                    showingAlert = true
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("确定要删除所有公共沙盒插件文件吗？已启用这些插件的沙盒应用将不再加载它们。")
        }
        .confirmationDialog(
            pendingDeleteTweak.map { "删除「\($0.name)」？" } ?? "删除该沙盒插件？",
            isPresented: Binding(
                get: { pendingDeleteTweak != nil },
                set: { if !$0 { pendingDeleteTweak = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = pendingDeleteTweak {
                Button("删除", role: .destructive) {
                    deleteTweak(target)
                    pendingDeleteTweak = nil
                }
            }
            Button("取消", role: .cancel) { pendingDeleteTweak = nil }
        } message: {
            if let target = pendingDeleteTweak {
                let affected = containerManager.installedApps.filter {
                    containerManager.isSharedTweakEnabled(target, for: $0)
                }.count
                Text(affected > 0
                     ? "该插件当前被 \(affected) 个沙盒应用启用，删除后这些应用将不再加载它，需要时可重新导入。"
                     : "删除后需要时需重新导入该插件文件。")
            }
        }
        .alert(alertTitle, isPresented: $showingAlert) {
            Button("好的", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
        .onAppear {
            reloadSharedTweaks()
        }
    }

    private func reloadSharedTweaks() {
        sharedTweaks = containerManager.getSharedTweaks()
    }

    private func deleteTweak(_ tweak: ContainerTweakItem) {
        do {
            try containerManager.deleteSharedTweak(tweak)
            reloadSharedTweaks()
        } catch {
            alertTitle = "删除失败"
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
            guard !urls.isEmpty else { return }
            let fm = FileManager.default
            let tempDir = fm.temporaryDirectory.appendingPathComponent("SharedTweakImports", isDirectory: true)
            try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

            var stagedURLs: [URL] = []
            for url in urls {
                let stop = url.startAccessingSecurityScopedResource()
                defer { if stop { url.stopAccessingSecurityScopedResource() } }
                let target = tempDir.appendingPathComponent(url.lastPathComponent)
                try? fm.removeItem(at: target)
                if (try? fm.copyItem(at: url, to: target)) != nil {
                    stagedURLs.append(target)
                } else {
                    stagedURLs.append(url)
                }
            }

            Task {
                await MainActor.run {
                    isImporting = true
                    importStatusText = "正在解析并签名沙盒插件..."
                }
                var imported: [String] = []
                var lastError: Error? = nil
                for stagedURL in stagedURLs {
                    do {
                        let names = try await containerManager.importSharedTweak(from: stagedURL)
                        imported.append(contentsOf: names)
                    } catch {
                        lastError = error
                    }
                    try? fm.removeItem(at: stagedURL)
                }
                await MainActor.run {
                    isImporting = false
                    reloadSharedTweaks()
                    if let err = lastError, imported.isEmpty {
                        alertTitle = "导入失败"
                        alertMessage = err.localizedDescription
                        showingAlert = true
                    } else if !imported.isEmpty {
                        GnoixToastCenter.shared.showSuccess(
                            "已添加 \(imported.count) 个沙盒插件：\n\(imported.joined(separator: "\n"))",
                            title: "导入成功"
                        )
                    }
                }
            }
        }
    }
}
