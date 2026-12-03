//
//  ContainerCategoryManageSheet.swift
//  Gnoix
//
//  沙盒应用分类管理面板
//

import SwiftUI

public struct ContainerCategoryManageSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var categoryManager = ContainerCategoryManager.shared
    @State private var newCategoryInput: String = ""
    @State private var categoryToDelete: String? = nil
    @State private var showingDeleteAlert = false
    
    public init() {}
    
    public var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "tag.fill")
                            .foregroundColor(.accentColor)
                            .font(.system(size: 15))
                        
                        TextField("输入新分类名称 (如：影音、黑客、办公)", text: $newCategoryInput)
                            .font(.system(size: 14.5))
                        
                        if !newCategoryInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button {
                                let name = newCategoryInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                if categoryManager.addCategory(name) {
                                    newCategoryInput = ""
                                }
                            } label: {
                                Text("添加")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Color.accentColor)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("新增自定义分类")
                } footer: {
                    Text("新建的分类将出现在所有沙盒应用的分类选择列表中。")
                        .font(.system(size: 11.5))
                }
                
                Section {
                    if categoryManager.categories.isEmpty {
                        Text("暂无自定义分类，请在上方添加")
                            .font(.system(size: 13.5))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(categoryManager.categories, id: \.self) { cat in
                            HStack {
                                Label {
                                    Text(cat)
                                        .font(.system(size: 15, weight: .medium))
                                } icon: {
                                    Image(systemName: "folder.fill")
                                        .foregroundColor(.accentColor.opacity(0.8))
                                }
                                
                                Spacer()
                                
                                let count = GnoixContainerManager.shared.installedApps.filter {
                                    categoryManager.category(for: $0) == cat
                                }.count
                                Text("\(count) 个应用")
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    withAnimation {
                                        categoryManager.deleteCategory(cat)
                                    }
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                        .onDelete { indexSet in
                            for idx in indexSet {
                                let cat = categoryManager.categories[idx]
                                categoryManager.deleteCategory(cat)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("已创建分类 (\(categoryManager.categories.count))")
                        Spacer()
                        Text("左滑可删除")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("沙盒分类管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if !categoryManager.categories.isEmpty {
                        EditButton()
                            .font(.system(size: 15))
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
        }
    }
}
