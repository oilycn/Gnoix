import SwiftUI

public struct ContainerAppReorderSheetView: View {
    @ObservedObject var containerManager = GnoixContainerManager.shared
    @Environment(\.dismiss) private var dismiss
    
    @State private var pinnedItems: [ContainerAppItem] = []
    @State private var regularItems: [ContainerAppItem] = []
    
    public init() {}
    
    public var body: some View {
        NavigationView {
            List {
                if !pinnedItems.isEmpty {
                    Section {
                        ForEach(pinnedItems) { app in
                            reorderRow(app: app, inPinnedSection: true)
                        }
                        .onMove { source, destination in
                            pinnedItems.move(fromOffsets: source, toOffset: destination)
                            persistOrder()
                        }
                    } header: {
                        Text("已置顶（仅在置顶区内排序）")
                            .font(.system(size: 12))
                            .textCase(nil)
                    }
                }
                
                Section {
                    ForEach(regularItems) { app in
                        reorderRow(app: app, inPinnedSection: false)
                    }
                    .onMove { source, destination in
                        regularItems.move(fromOffsets: source, toOffset: destination)
                        persistOrder()
                    }
                } header: {
                    Text(pinnedItems.isEmpty
                         ? "按住右侧三条线可直接上下拖拽排序，或点击方向键微调。"
                         : "其他应用（仅在普通区内排序）")
                        .font(.system(size: 12))
                        .textCase(nil)
                }
                
                Section {
                    Button(role: .destructive) {
                        containerManager.resetCustomAppOrder()
                        reloadItems()
                    } label: {
                        HStack {
                            Image(systemName: "arrow.counterclockwise")
                            Text("重置为最新安装默认排序")
                        }
                        .font(.system(size: 14))
                    }
                }
            }
            .listStyle(.insetGrouped)
            .environment(\.editMode, .constant(.active))
            .navigationTitle("自定义应用排序")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
            .onAppear {
                reloadItems()
            }
        }
    }
    
    @ViewBuilder
    private func reorderRow(app: ContainerAppItem, inPinnedSection: Bool) -> some View {
        HStack(spacing: 12) {
            if let icon = app.iconImage {
                Image(uiImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 40, height: 40)
                    .cornerRadius(9)
                    .overlay(
                        RoundedRectangle(cornerRadius: 9)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
            } else {
                RoundedRectangle(cornerRadius: 9)
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 40, height: 40)
                    .overlay(
                        Image(systemName: "app.fill")
                            .foregroundColor(.accentColor)
                            .font(.system(size: 20))
                    )
            }
            
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(app.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    
                    if inPinnedSection {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10))
                            .foregroundColor(.orange)
                    }
                }
                
                HStack(spacing: 8) {
                    Text("v\(app.version)")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Text("•")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary.opacity(0.5))
                    Text(app.sizeString)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
            
            Spacer()
            
            // 快捷单步上下调整按键（严格限制在所属分区内）
            HStack(spacing: 4) {
                Button {
                    move(app: app, inPinnedSection: inPinnedSection, delta: -1)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(canMove(app: app, inPinnedSection: inPinnedSection, delta: -1) ? .accentColor : .secondary.opacity(0.3))
                        .frame(width: 28, height: 28)
                        .background(Color(UIColor.tertiarySystemFill))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canMove(app: app, inPinnedSection: inPinnedSection, delta: -1))
                
                Button {
                    move(app: app, inPinnedSection: inPinnedSection, delta: 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(canMove(app: app, inPinnedSection: inPinnedSection, delta: 1) ? .accentColor : .secondary.opacity(0.3))
                        .frame(width: 28, height: 28)
                        .background(Color(UIColor.tertiarySystemFill))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canMove(app: app, inPinnedSection: inPinnedSection, delta: 1))
            }
        }
        .padding(.vertical, 4)
    }
    
    private func reloadItems() {
        let all = containerManager.installedApps
        pinnedItems = all.filter { containerManager.isAppPinned($0) }
        regularItems = all.filter { !containerManager.isAppPinned($0) }
    }
    
    private func persistOrder() {
        let orderedIDs = pinnedItems.map(\.id) + regularItems.map(\.id)
        containerManager.applyDisplayedCustomOrder(orderedIDs)
    }
    
    private func canMove(app: ContainerAppItem, inPinnedSection: Bool, delta: Int) -> Bool {
        let list = inPinnedSection ? pinnedItems : regularItems
        guard let index = list.firstIndex(where: { $0.id == app.id }) else { return false }
        let target = index + delta
        return target >= 0 && target < list.count
    }
    
    private func move(app: ContainerAppItem, inPinnedSection: Bool, delta: Int) {
        if inPinnedSection {
            guard let index = pinnedItems.firstIndex(where: { $0.id == app.id }) else { return }
            let target = index + delta
            guard target >= 0 && target < pinnedItems.count else { return }
            pinnedItems.swapAt(index, target)
        } else {
            guard let index = regularItems.firstIndex(where: { $0.id == app.id }) else { return }
            let target = index + delta
            guard target >= 0 && target < regularItems.count else { return }
            regularItems.swapAt(index, target)
        }
        persistOrder()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}
