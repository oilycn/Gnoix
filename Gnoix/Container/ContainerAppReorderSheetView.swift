import SwiftUI

public struct ContainerAppReorderSheetView: View {
    @ObservedObject var containerManager = GnoixContainerManager.shared
    @Environment(\.dismiss) private var dismiss
    
    @State private var items: [ContainerAppItem] = []
    
    public init() {}
    
    public var body: some View {
        NavigationView {
            List {
                Section {
                    ForEach(items) { app in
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
                                    
                                    if app.isPinned {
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
                            
                            // 快捷单步上下调整按键
                            HStack(spacing: 4) {
                                Button {
                                    moveUp(app: app)
                                } label: {
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundColor(canMoveUp(app: app) ? .accentColor : .secondary.opacity(0.3))
                                        .frame(width: 28, height: 28)
                                        .background(Color(UIColor.tertiarySystemFill))
                                        .clipShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .disabled(!canMoveUp(app: app))
                                
                                Button {
                                    moveDown(app: app)
                                } label: {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundColor(canMoveDown(app: app) ? .accentColor : .secondary.opacity(0.3))
                                        .frame(width: 28, height: 28)
                                        .background(Color(UIColor.tertiarySystemFill))
                                        .clipShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .disabled(!canMoveDown(app: app))
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onMove(perform: handleMove)
                } header: {
                    Text("按住右侧三条线可直接上下拖拽排序，或点击方向键微调。")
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
    
    private func reloadItems() {
        items = containerManager.installedApps
    }
    
    private func handleMove(from source: IndexSet, to destination: Int) {
        items.move(fromOffsets: source, toOffset: destination)
        let newIDs = items.map { $0.id }
        containerManager.setCustomAppOrder(newIDs)
    }
    
    private func canMoveUp(app: ContainerAppItem) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == app.id }) else { return false }
        return index > 0
    }
    
    private func canMoveDown(app: ContainerAppItem) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == app.id }) else { return false }
        return index < items.count - 1
    }
    
    private func moveUp(app: ContainerAppItem) {
        guard let index = items.firstIndex(where: { $0.id == app.id }), index > 0 else { return }
        items.swapAt(index, index - 1)
        let newIDs = items.map { $0.id }
        containerManager.setCustomAppOrder(newIDs)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
    
    private func moveDown(app: ContainerAppItem) {
        guard let index = items.firstIndex(where: { $0.id == app.id }), index < items.count - 1 else { return }
        items.swapAt(index, index + 1)
        let newIDs = items.map { $0.id }
        containerManager.setCustomAppOrder(newIDs)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}
