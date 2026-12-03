//
//  CustomWebPagesManagementView.swift
//  宿主 UI：自定义网页管理（不属于任何模块）
//

import SwiftUI
import GnoixPluginKit

// MARK: - Custom Web Pages Management View (自定义页面独立管理)
struct CustomWebPagesManagementView: View {
    @EnvironmentObject var preferencesManager: UserPreferencesManager
    @State private var showingAddCustomWebPage = false
    
    var body: some View {
        List {
            if !preferencesManager.preferences.customWebPages.isEmpty {
                Section("默认主页显示") {
                    Picker("当前主页", selection: Binding(
                        get: {
                            preferencesManager.selectedCustomWebPage?.id ?? preferencesManager.preferences.customWebPages.first?.id ?? UUID()
                        },
                        set: { selectedId in
                            if let selectedPage = preferencesManager.preferences.customWebPages.first(where: { $0.id == selectedId }) {
                                preferencesManager.setSelectedCustomWebPageId(selectedPage.id)
                                NotificationCenter.default.post(
                                    name: NSNotification.Name("SwitchToCustomPage"),
                                    object: selectedPage
                                )
                            }
                        }
                    )) {
                        ForEach(preferencesManager.preferences.customWebPages) { page in
                            Text(page.name).tag(page.id)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
            
            Section {
                webPageRows
            } header: {
                Text("全部网页 (\(preferencesManager.preferences.customWebPages.count))")
            } footer: {
                Text("添加的自定义页面可在首页或侧边栏直接载入浏览。")
            }
        }
        .navigationTitle("自定义页面管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(action: { showingAddCustomWebPage = true }) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 18))
                }
            }
        }
        .sheet(isPresented: $showingAddCustomWebPage) {
            AddCustomWebPageView()
        }
    }
    
    @ViewBuilder
    private var webPageRows: some View {
        if preferencesManager.preferences.customWebPages.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(size: 36))
                    .foregroundColor(.secondary)
                Text("暂无自定义页面")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Text("点击右上角「+」即可添加独立网页入口")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        } else {
            ForEach(preferencesManager.preferences.customWebPages) { webPage in
                CustomWebPageRow(
                    webPage: webPage,
                    onToggle: {
                        preferencesManager.toggleCustomWebPageEnabled(webPage)
                    },
                    onDelete: {
                        preferencesManager.removeCustomWebPage(webPage)
                    }
                )
            }
        }
    }
}

struct CustomWebPageRow: View {
    let webPage: CustomWebPage
    let onToggle: () -> Void
    let onDelete: () -> Void
    
    @State private var showingDeleteAlert = false
    
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(webPage.name)
                    .font(.body)
                    .fontWeight(.medium)
                    .foregroundColor(webPage.isEnabled ? .primary : .secondary)
                
                Text(webPage.url)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            
            Spacer()
            
            Toggle("", isOn: Binding(
                get: { webPage.isEnabled },
                set: { _ in onToggle() }
            ))
            .labelsHidden()
            
            Button(action: {
                showingDeleteAlert = true
            }) {
                Image(systemName: "trash")
                    .foregroundColor(.red)
                    .font(.caption)
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.vertical, 8)
        .alert("删除页面", isPresented: $showingDeleteAlert) {
            Button("取消", role: .cancel) { }
            Button("删除", role: .destructive) {
                onDelete()
            }
        } message: {
            Text("确定要删除「\(webPage.name)」吗？")
        }
    }
}
