import SwiftUI
import UniformTypeIdentifiers

/// 外部 IPA 文档选择器
struct IPAImportPickerView: UIViewControllerRepresentable {
    @Environment(\.presentationMode) var presentationMode
    let onSelected: (URL) -> Void
    let onError: (String) -> Void
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker: UIDocumentPickerViewController
        let types = [
            UTType(filenameExtension: "ipa") ?? .data,
            UTType.archive,
            .data
        ]
        picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }
    
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
    
    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: IPAImportPickerView
        
        init(_ parent: IPAImportPickerView) {
            self.parent = parent
        }
        
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                parent.presentationMode.wrappedValue.dismiss()
                return
            }
            
            // 异步后台沙盒转存，彻底避免主线程因拷贝上百 MB 文件或读取 iCloud 导致系统假死
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else { return }
                
                let shouldStop = url.startAccessingSecurityScopedResource()
                defer {
                    if shouldStop { url.stopAccessingSecurityScopedResource() }
                }
                
                let fileManager = FileManager.default
                let importsDir = fileManager.temporaryDirectory.appendingPathComponent("IPAImports", isDirectory: true)
                try? fileManager.createDirectory(at: importsDir, withIntermediateDirectories: true, attributes: nil)
                let targetURL = importsDir.appendingPathComponent(url.lastPathComponent)
                try? fileManager.removeItem(at: targetURL)
                
                var finalURL = url
                do {
                    try fileManager.copyItem(at: url, to: targetURL)
                    finalURL = targetURL
                } catch {
                    NSLog("[IPAImportPickerView] 拷贝失败: %@，尝试使用原 URL", error.localizedDescription)
                }
                
                DispatchQueue.main.async {
                    self.parent.onSelected(finalURL)
                    self.parent.presentationMode.wrappedValue.dismiss()
                }
            }
        }
        
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.presentationMode.wrappedValue.dismiss()
        }
    }
}
