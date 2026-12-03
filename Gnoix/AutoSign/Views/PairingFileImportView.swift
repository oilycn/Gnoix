import SwiftUI
import UniformTypeIdentifiers

/// 配对文件导入视图 (支持系统文件选择器)
struct PairingFileImportView: UIViewControllerRepresentable {
    @Environment(\.presentationMode) var presentationMode
    let onImported: (PairingFile) -> Void
    let onError: (String) -> Void
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types = [
            UTType(filenameExtension: "mobiledevicepairing") ?? .data,
            UTType.propertyList,
            UTType.xmlPropertyList,
            .data
        ]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }
    
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
    
    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: PairingFileImportView
        
        init(_ parent: PairingFileImportView) {
            self.parent = parent
        }
        
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                parent.presentationMode.wrappedValue.dismiss()
                return
            }
            
            // 异步后台沙盒转存与数据解析，彻底避免主线程因读取 iCloud/网络文件导致卡死
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else { return }
                
                let shouldStop = url.startAccessingSecurityScopedResource()
                defer {
                    if shouldStop { url.stopAccessingSecurityScopedResource() }
                }
                
                do {
                    let data = try Data(contentsOf: url)
                    let pairing = try PairingFile.parse(from: data, fileName: url.lastPathComponent)
                    DispatchQueue.main.async {
                        self.parent.onImported(pairing)
                        self.parent.presentationMode.wrappedValue.dismiss()
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.parent.onError("解析配对文件失败: \(error.localizedDescription)")
                        self.parent.presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
        
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.presentationMode.wrappedValue.dismiss()
        }
    }
}
