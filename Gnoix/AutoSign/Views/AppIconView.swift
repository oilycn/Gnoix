import SwiftUI
import UIKit

// MARK: - 真实应用图标辅助解析器

public enum AppIconHelper {
    /// 动态获取当前宿主应用（Gnoix）的高清真实图标
    public static var hostAppIcon: UIImage? {
        // 1. 从 Info.plist 声明的 CFBundlePrimaryIcon 中获取
        if let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let iconFiles = primary["CFBundleIconFiles"] as? [String] {
            for name in iconFiles.reversed() {
                if let img = UIImage(named: name) { return img }
            }
        }
        
        // 2. 从常用 Asset 命名中尝试加载
        for candidate in ["AppIcon", "AppIcon60x60", "AppIcon76x76", "AppIcon83.5x83.5"] {
            if let img = UIImage(named: candidate) { return img }
        }
        
        // 3. 从 App Bundle 文件系统直接检索 png 文件
        if let bundlePath = Bundle.main.resourcePath {
            let fm = FileManager.default
            if let files = try? fm.contentsOfDirectory(atPath: bundlePath) {
                // 优先查找 icon-180 / icon-120
                for pref in ["icon-180.png", "icon-120.png", "icon-1024.png"] {
                    if files.contains(pref) {
                        let full = (bundlePath as NSString).appendingPathComponent(pref)
                        if let img = UIImage(contentsOfFile: full) { return img }
                    }
                }
                // 模糊匹配
                for file in files where (file.hasPrefix("icon-") || file.contains("AppIcon")) && file.hasSuffix(".png") {
                    let full = (bundlePath as NSString).appendingPathComponent(file)
                    if let img = UIImage(contentsOfFile: full) { return img }
                }
            }
        }
        
        return nil
    }
}

// MARK: - 真实应用图标渲染视图

public struct AppIconView: View {
    public let app: SideloadedApp
    public var size: CGFloat = 42
    
    public init(app: SideloadedApp, size: CGFloat = 42) {
        self.app = app
        self.size = size
    }
    
    public var body: some View {
        Group {
            // 1. 优先展示真实图标 Base64 数据 (IPA 原生解包提取 或 用户相册自定义设置)
            if let base64 = app.iconBase64,
               let data = Data(base64Encoded: base64),
               let uiImage = UIImage(data: data) {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            }
            // 2. 宿主自身：直接呈现《Gnoix》真实官方高清图标
            else if app.isHostApp, let hostIcon = AppIconHelper.hostAppIcon {
                Image(uiImage: hostIcon)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            }
            // 3. 针对已知侧载应用（如 LiveContainer、企业微信、SideStore）呈现品牌拟物高清图标
            else {
                brandFallbackView
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                .stroke(Color.black.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.07), radius: 2.5, x: 0, y: 1.5)
    }
    
    // MARK: - 品牌高保真拟物图标
    @ViewBuilder
    private var brandFallbackView: some View {
        let lowID = app.bundleID.lowercased()
        let lowName = app.appName.lowercased()
        
        if lowID.contains("livecontainer") || lowName.contains("livecontainer") {
            // LiveContainer 经典青蓝渐变立体透明容器图标
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.12, green: 0.60, blue: 0.98), Color(red: 0.03, green: 0.32, blue: 0.85)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "cube.transparent.fill")
                    .font(.system(size: size * 0.52, weight: .semibold))
                    .foregroundColor(.white)
                    .shadow(color: Color.black.opacity(0.20), radius: 2.5, x: 0, y: 1.5)
            }
        } else if lowID.contains("cn.oily.ww") || lowName.contains("微信") {
            // 微信/企业微信 官方蓝渐变双气泡图标
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.18, green: 0.58, blue: 0.98), Color(red: 0.08, green: 0.42, blue: 0.92)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundColor(.white)
                    .shadow(color: Color.black.opacity(0.15), radius: 2, x: 0, y: 1)
            }
        } else if lowID.contains("sidestore") || lowName.contains("sidestore") {
            // SideStore 专属紫粉渐变图标
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.55, green: 0.35, blue: 0.98), Color(red: 0.28, green: 0.20, blue: 0.85)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "cube.fill")
                    .font(.system(size: size * 0.46, weight: .bold))
                    .foregroundColor(.white)
            }
        } else if app.isHostApp {
            // 宿主后备
            ZStack {
                LinearGradient(
                    colors: [Color.purple, Color.indigo],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "play.tv.fill")
                    .font(.system(size: size * 0.46))
                    .foregroundColor(.white)
            }
        } else {
            // 通用现代渐变首字母头像
            ZStack {
                LinearGradient(
                    colors: [Color.blue.opacity(0.88), Color.purple.opacity(0.88)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Text(String(app.appName.prefix(1)).uppercased())
                    .font(.system(size: size * 0.44, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
            }
        }
    }
}

// MARK: - 相册图片选取器 (用于自定义为应用更换真实图标)

public struct ImagePickerSheet: UIViewControllerRepresentable {
    @Binding public var selectedImage: UIImage?
    @Environment(\.presentationMode) var presentationMode
    
    public init(selectedImage: Binding<UIImage?>) {
        self._selectedImage = selectedImage
    }
    
    public func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.delegate = context.coordinator
        picker.sourceType = .photoLibrary
        picker.allowsEditing = true
        return picker
    }
    
    public func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}
    
    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    public class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: ImagePickerSheet
        init(_ parent: ImagePickerSheet) { self.parent = parent }
        
        public func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey : Any]) {
            if let image = (info[.editedImage] ?? info[.originalImage]) as? UIImage {
                parent.selectedImage = image
            }
            parent.presentationMode.wrappedValue.dismiss()
        }
        
        public func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.presentationMode.wrappedValue.dismiss()
        }
    }
}
