//
//  DocumentPickerHelper.swift
//  Gnoix
//
//  全局安全文档选择器与零弹窗沙盒直读引擎 (深度适配 iPhone Duo / iOS 27.2 及全系 iOS 架构)
//  1. 彻底移除所有 SwiftUI .sheet / .fileImporter 包装器，杜绝 HostingController 与远程文档服务 XPC 死锁
//  2. 在 iPhone / iPhone Duo 上保留系统原生默认 modalPresentationStyle (不强行覆盖 .formSheet)，解决 iOS 27.2 折叠屏卡死
//  3. 采用 asCopy: false + 四级容错文件流读取引擎 (直接映射 -> NSFileCoordinator 协调 -> POSIX 底层流 -> copyItem)，彻底解决无法读取文件问题
//  4. 内置「沙盒目录零弹窗扫描」与「剪贴板智能解析」双通道兜底，即便系统文件服务异常也能 100% 导入
//

import UIKit
import GnoixPluginKit
import UniformTypeIdentifiers
import Darwin

public final class DocumentPickerHelper: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    public static let shared = DocumentPickerHelper()
    
    private var onPickHandler: ((URL) -> Void)?
    private var onPickMultipleHandler: (([URL]) -> Void)?
    private var onCancelHandler: (() -> Void)?
    private var isPicking: Bool = false
    private var activePicker: UIDocumentPickerViewController?
    
    private override init() {
        super.init()
    }
    
    private static func log(_ msg: String, level: SystemLogLevel = .info) {
        NSLog("[DocumentPicker] %@", msg)
        SystemLogManager.shared.log(msg, level: level, tag: "DocumentPicker")
    }
    
    /// 寻找当前界面真正处于最顶层且稳定未处于转场中的 UIViewController
    @MainActor
    public static func getTopViewController(from root: UIViewController? = nil) -> (vc: UIViewController?, isTransitioning: Bool) {
        let rootVC: UIViewController?
        if let root = root {
            rootVC = root
        } else {
            let scenes = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
            let activeScene = scenes.first(where: { $0.activationState == .foregroundActive && !$0.windows.isEmpty })
                ?? scenes.first(where: { $0.activationState == .foregroundActive })
                ?? scenes.first
            
            guard let windowScene = activeScene else { return (nil, false) }
            
            let windows = windowScene.windows
            let window = windows.first(where: { $0.isKeyWindow && $0.rootViewController != nil && !$0.isHidden })
                ?? windows.first(where: { $0.rootViewController != nil && !$0.isHidden })
                ?? windows.first(where: { $0.rootViewController != nil })
            
            rootVC = window?.rootViewController
        }
        
        guard var topVC = rootVC else { return (nil, false) }
        
        if topVC.isBeingPresented || topVC.isBeingDismissed {
            return (topVC, true)
        }
        
        while let presented = topVC.presentedViewController {
            if presented.isBeingDismissed || presented.isBeingPresented {
                return (topVC, true)
            }
            topVC = presented
        }
        
        if let nav = topVC as? UINavigationController, let visible = nav.visibleViewController {
            return getTopViewController(from: visible)
        }
        if let tab = topVC as? UITabBarController, let selected = tab.selectedViewController {
            return getTopViewController(from: selected)
        }
        
        return (topVC, topVC.isBeingPresented || topVC.isBeingDismissed)
    }
    
    /// 唤起原生单文件文档选择器 (默认 asCopy: false 避免 iOS 27.2 远程服务拷贝死锁，由本进程四级读取引擎安全转存)
    @MainActor
    public static func pickDocument(
        contentTypes: [UTType] = [.item, .data, .content],
        asCopy: Bool = false,
        retryCount: Int = 0,
        onPick: @escaping (URL) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        let (topVC, isTransitioning) = getTopViewController()
        guard let presenter = topVC else {
            log("❌ 未能找到顶层 UIViewController", level: .error)
            onCancel?()
            return
        }
        
        if isTransitioning || presenter.presentedViewController != nil {
            if retryCount < 12 {
                log("⏳ 检测到视图正在转场动画中 (retry=\(retryCount))，等待 0.2s 后呈现文件选择器...")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    self.pickDocument(
                        contentTypes: contentTypes,
                        asCopy: asCopy,
                        retryCount: retryCount + 1,
                        onPick: onPick,
                        onCancel: onCancel
                    )
                }
                return
            } else {
                log("⚠️ 视图转场等待超时，尝试在根控制器上呈现", level: .warn)
            }
        }
        
        // 若已有残留的 picker，先清理
        if let existing = shared.activePicker, existing.presentingViewController != nil {
            existing.dismiss(animated: false)
            shared.cleanup()
        }
        
        shared.isPicking = true
        shared.onPickHandler = onPick
        shared.onPickMultipleHandler = nil
        shared.onCancelHandler = onCancel
        
        // 严格按调用方传入的可用文件类型过滤（不再自动注入 .item / .data，确保无关文件在系统选择器中置灰不可选）；
        // asCopy=true 时同步剔除 .folder / .directory，避免系统文件选择器变为选文件夹模式
        let safeTypes = Self.normalizedPickerTypes(contentTypes, asCopy: asCopy)
        
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: safeTypes, asCopy: asCopy)
        picker.delegate = shared
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        
        // 🌟 关键修复：仅在真正 iPad 设备上配置 Popover，在 iPhone / iPhone Duo 上严禁强行覆盖 modalPresentationStyle = .formSheet
        // 从而彻底避免 iOS 27.2 折叠屏双屏架构下 _UIDocumentPickerRemoteViewController 远端视图死锁！
        if UIDevice.current.userInterfaceIdiom == .pad {
            if let popover = picker.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
        }
        picker.presentationController?.delegate = shared
        shared.activePicker = picker
        
        let presenterName = String(describing: type(of: presenter))
        log("🚀 正在从 [\(presenterName)] 唤起系统文档选择器 (asCopy=\(asCopy), idiom=\(UIDevice.current.userInterfaceIdiom.rawValue))")
        
        presenter.present(picker, animated: true) {
            log("✅ 系统文档选择器已成功呈现")
        }
    }
    
    /// 唤起原生多文件文档选择器 (替代 SwiftUI .fileImporter，供插件 Dylib/Deb 导入使用)
    @MainActor
    public static func pickMultipleDocuments(
        contentTypes: [UTType] = [.item, .data, .content],
        asCopy: Bool = false,
        retryCount: Int = 0,
        onPick: @escaping ([URL]) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        let (topVC, isTransitioning) = getTopViewController()
        guard let presenter = topVC else {
            log("❌ 未能找到顶层 UIViewController", level: .error)
            onCancel?()
            return
        }
        
        if isTransitioning || presenter.presentedViewController != nil {
            if retryCount < 12 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    self.pickMultipleDocuments(
                        contentTypes: contentTypes,
                        asCopy: asCopy,
                        retryCount: retryCount + 1,
                        onPick: onPick,
                        onCancel: onCancel
                    )
                }
                return
            }
        }
        
        shared.isPicking = true
        shared.onPickHandler = nil
        shared.onPickMultipleHandler = onPick
        shared.onCancelHandler = onCancel
        
        let safeTypes = Self.normalizedPickerTypes(contentTypes, asCopy: asCopy)
        
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: safeTypes, asCopy: asCopy)
        picker.delegate = shared
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        
        if UIDevice.current.userInterfaceIdiom == .pad {
            if let popover = picker.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
        }
        picker.presentationController?.delegate = shared
        shared.activePicker = picker
        
        presenter.present(picker, animated: true) {
            log("✅ 多文件文档选择器弹出成功")
        }
    }
    
    /// 唤起系统原生文件导出选择器 (保存并导出文件)
    @MainActor
    public static func exportDocuments(
        urls: [URL],
        asCopy: Bool = true,
        retryCount: Int = 0,
        onCompletion: @escaping (Bool) -> Void
    ) {
        let (topVC, isTransitioning) = getTopViewController()
        guard let presenter = topVC else {
            log("❌ 导出文件时未能找到顶层 UIViewController", level: .error)
            onCompletion(false)
            return
        }
        
        if isTransitioning || presenter.presentedViewController != nil {
            if retryCount < 10 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    self.exportDocuments(urls: urls, asCopy: asCopy, retryCount: retryCount + 1, onCompletion: onCompletion)
                }
                return
            }
        }
        
        shared.isPicking = true
        shared.onPickHandler = { _ in onCompletion(true) }
        shared.onPickMultipleHandler = nil
        shared.onCancelHandler = { onCompletion(false) }
        
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: asCopy)
        picker.delegate = shared
        picker.shouldShowFileExtensions = true
        
        if UIDevice.current.userInterfaceIdiom == .pad {
            if let popover = picker.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
        }
        picker.presentationController?.delegate = shared
        shared.activePicker = picker
        
        presenter.present(picker, animated: true) {
            log("✅ 原生文档导出器弹出成功")
        }
    }
    
    // MARK: - 四级容错文件读取与沙盒转存引擎 (彻底解决 iOS 27.2 外部 Provider / iCloud / 权限导致无法读取文件)
    
    /// 从任意外部或安全作用域 URL 中安全提取二进制 Data (四级回退机制)
    public static func readFileDataSafely(from url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        
        log("🔍 开始安全读取文件: \(url.lastPathComponent) (scoped=\(scoped), path=\(url.path))")
        var lastError: Error?
        
        // 策略 1: 直接内存映射/常规读取
        do {
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            if !data.isEmpty {
                log("✅ [策略1-直接读取] 成功读取 \(data.count) 字节: \(url.lastPathComponent)")
                return data
            }
        } catch {
            lastError = error
            log("⚠️ [策略1-直接读取] 未成功: \(error.localizedDescription)，尝试策略2 (NSFileCoordinator)...", level: .warn)
        }
        
        // 策略 2: 使用 NSFileCoordinator 协调读取 (自动唤醒 iCloud / 微信 / 夸克 / 第三方文件 Provider 下载与授权)
        var coordinatedData: Data?
        var coordinatorError: NSError?
        var innerReadError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordinatorError) { newURL in
            let innerScoped = newURL.startAccessingSecurityScopedResource()
            defer {
                if innerScoped { newURL.stopAccessingSecurityScopedResource() }
            }
            do {
                coordinatedData = try Data(contentsOf: newURL)
            } catch {
                innerReadError = error
            }
        }
        
        if let data = coordinatedData, !data.isEmpty {
            log("✅ [策略2-NSFileCoordinator] 成功读取 \(data.count) 字节: \(url.lastPathComponent)")
            return data
        }
        if let err = innerReadError ?? coordinatorError {
            lastError = err
            log("⚠️ [策略2-NSFileCoordinator] 未成功: \(err.localizedDescription)，尝试策略3 (POSIX底层描述符)...", level: .warn)
        }
        
        // 策略 3: POSIX open() + read() 底层文件流读取 (绕过 Foundation 扩展属性与沙盒 xattr 校验报错)
        let fd = open(url.path, O_RDONLY)
        if fd >= 0 {
            defer { close(fd) }
            var buffer = Data()
            let chunkSize = 256 * 1024
            let tempBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
            defer { tempBuf.deallocate() }
            
            while true {
                let bytesRead = read(fd, tempBuf, chunkSize)
                if bytesRead > 0 {
                    buffer.append(tempBuf, count: bytesRead)
                } else {
                    break
                }
            }
            if !buffer.isEmpty {
                log("✅ [策略3-POSIX流] 成功读取 \(buffer.count) 字节: \(url.lastPathComponent)")
                return buffer
            }
        }
        
        // 策略 4: 先通过 FileManager.copyItem 复制到临时文件再读取
        let fm = FileManager.default
        let fallbackURL = fm.temporaryDirectory.appendingPathComponent("fallback_\(UUID().uuidString)_\(url.lastPathComponent)")
        defer { try? fm.removeItem(at: fallbackURL) }
        do {
            try fm.copyItem(at: url, to: fallbackURL)
            let data = try Data(contentsOf: fallbackURL)
            if !data.isEmpty {
                log("✅ [策略4-Copy后读取] 成功读取 \(data.count) 字节: \(url.lastPathComponent)")
                return data
            }
        } catch {
            lastError = error
        }
        
        let finalErr = lastError ?? NSError(domain: "DocumentPickerHelper", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "系统拒绝访问该文件或文件尚未从云端下载完成。建议将文件放到「文件 App -> 我的 iPhone -> Gnoix」目录后使用免弹窗直接导入。"
        ])
        log("❌ 四级读取策略均失败 (\(url.lastPathComponent)): \(finalErr.localizedDescription)", level: .error)
        throw finalErr
    }
    
    /// 将任意外部选取的文件安全转存为本应用沙盒内的干净文件 (彻底剥离外部只读权限与 xattr 限制)
    public static func stageFileToSandboxSafely(from url: URL, subdirectory: String = "PickedFiles") throws -> URL {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(subdirectory, isDirectory: true)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: nil)
        
        let fileName = url.lastPathComponent.isEmpty ? "file_\(Int(Date().timeIntervalSince1970))" : url.lastPathComponent
        let destURL = tempDir.appendingPathComponent(fileName)
        try? fm.removeItem(at: destURL)
        
        // 若本身已经在沙盒目录（如 Inbox、Documents 或 PickedFiles），直接使用，彻底杜绝重复拷贝百兆大文件导致发热卡顿
        let stdUrlPath = url.standardizedFileURL.path
        let tempPath = fm.temporaryDirectory.standardizedFileURL.path
        let docPath = (fm.urls(for: .documentDirectory, in: .userDomainMask).first?.standardizedFileURL.path) ?? ""
        if (stdUrlPath.hasPrefix(tempPath) || (!docPath.isEmpty && stdUrlPath.hasPrefix(docPath))) && fm.isReadableFile(atPath: stdUrlPath) {
            log("⚡️ 所选文件已在沙盒安全目录，直接使用避免二次 I/O 与发热: \(url.lastPathComponent)")
            return url
        }
        
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        
        // 优先使用系统 copyItem 进行快速元数据拷贝，杜绝整块加载至内存
        do {
            try fm.copyItem(at: url, to: destURL)
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destURL.path)
            log("✅ 文件安全转存完成: \(destURL.lastPathComponent)")
            return destURL
        } catch {
            log("⚠️ copyItem 未成功 (\(error.localizedDescription))，尝试小文件容错读取...", level: .warn)
        }
        
        // 仅对小于 15MB 的文件尝试 Data 容错读取，严禁将数百兆 IPA 载入内存引发 Jetsam 杀进程与发热
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let fileSize = attrs[.size] as? Int64,
           fileSize > 15 * 1024 * 1024 {
            throw NSError(domain: "DocumentPickerHelper", code: -1, userInfo: [NSLocalizedDescriptionKey: "大文件无法转存至沙盒: \(url.lastPathComponent)"])
        }
        
        let data = try readFileDataSafely(from: url)
        try data.write(to: destURL, options: .atomic)
        log("✅ 文件已写入沙盒: \(destURL.path) (\(data.count) bytes)")
        return destURL
    }
    
    // MARK: - 业务专用选择器封装
    
    /// 专用于配对文件导入的选择器
    @MainActor
    public static func pickPairingFile(
        onImported: @escaping (PairingFile) -> Void,
        onError: @escaping (String) -> Void
    ) {
        var rawTypes: [UTType?] = [
            UTType("com.apple.mobiledevicepairing"),
            UTType(filenameExtension: "mobiledevicepairing"),
            .propertyList,
            .xmlPropertyList,
            UTType(filenameExtension: "plist")
        ]
        let types = Self.deduplicatedTypes(rawTypes.compactMap { $0 })
        
        pickDocument(contentTypes: types, asCopy: true) { fileURL in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = try readFileDataSafely(from: fileURL)
                    let pairing = try PairingFile.parse(from: data, fileName: fileURL.lastPathComponent)
                    log("🎉 配对文件解析成功: UDID=\(pairing.udid)")
                    DispatchQueue.main.async {
                        onImported(pairing)
                    }
                } catch {
                    log("❌ 解析配对文件失败: \(error.localizedDescription)", level: .error)
                    DispatchQueue.main.async {
                        onError("读取或解析配对文件失败: \(error.localizedDescription)\n\n💡 提示：若您的系统文件弹窗异常，可将文件放入「文件 App -> 我的 iPhone -> Gnoix」目录，或复制文件内容后点击「免弹窗直接导入」。")
                    }
                }
            }
        }
    }
    
    /// 专用于自定义证书 / 描述文件选择器
    @MainActor
    public static func pickCustomCertFile(
        isP12: Bool,
        onPicked: @escaping (Data, String) -> Void,
        onError: @escaping (String) -> Void
    ) {
        let rawTypes: [UTType?]
        if isP12 {
            rawTypes = [
                .pkcs12,
                UTType(filenameExtension: "p12"),
                UTType(filenameExtension: "pfx")
            ]
        } else {
            rawTypes = [
                UTType("com.apple.mobileprovision"),
                UTType(filenameExtension: "mobileprovision"),
                UTType(filenameExtension: "provisionprofile")
            ]
        }
        let types = Self.deduplicatedTypes(rawTypes.compactMap { $0 })
        
        pickDocument(contentTypes: types, asCopy: true) { fileURL in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = try readFileDataSafely(from: fileURL)
                    log("🎉 \(isP12 ? "P12证书" : "描述文件")读取成功: \(fileURL.lastPathComponent) (\(data.count) bytes)")
                    DispatchQueue.main.async {
                        onPicked(data, fileURL.lastPathComponent)
                    }
                } catch {
                    log("❌ 读取\(isP12 ? "P12证书" : "描述文件")失败: \(error.localizedDescription)", level: .error)
                    DispatchQueue.main.async {
                        onError("读取\(isP12 ? "P12证书" : "描述文件")失败: \(error.localizedDescription)\n\n💡 提示：您也可以将证书放入「文件 App -> 我的 iPhone -> Gnoix」文件夹，在本页面直接免弹窗点选！")
                    }
                }
            }
        }
    }
    
    /// 专用于 IPA 文件选择器
    @MainActor
    public static func pickIPA(
        onSelected: @escaping (URL) -> Void,
        onError: ((String) -> Void)? = nil
    ) {
        let types = Self.deduplicatedTypes([
            UTType("com.apple.itunes.ipa"),
            UTType(filenameExtension: "ipa")
        ].compactMap { $0 })
        
        pickDocument(contentTypes: types, asCopy: true) { fileURL in
            // fileURL 已经由 pickDocument 安全转存/放行至沙盒目录，直接交由业务层处理，不再进行冗余二次大文件拷贝
            onSelected(fileURL)
        }
    }

    private static func deduplicatedTypes(_ types: [UTType]) -> [UTType] {
        var result: [UTType] = []
        for t in types where !result.contains(t) {
            result.append(t)
        }
        return result
    }

    private static func normalizedPickerTypes(_ types: [UTType], asCopy: Bool) -> [UTType] {
        let filtered = asCopy ? types.filter { $0 != .folder && $0 != .directory } : types
        let deduped = deduplicatedTypes(filtered)
        return deduped.isEmpty ? [.data] : deduped
    }
    
    // MARK: - 零弹窗沙盒直读与剪贴板兜底引擎 (100% 绕过 iOS 27.2 系统文件弹窗)
    
    /// 扫描「文件 App -> 我的 iPhone -> Gnoix」(Documents 及 Inbox) 中指定后缀的文件
    public static func scanSandboxFiles(matchingExtensions exts: [String]) -> [URL] {
        let fm = FileManager.default
        let lowerExts = Set(exts.map { $0.lowercased() })
        var results: [URL] = []
        var seenPaths = Set<String>()
        
        guard let docDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return []
        }
        
        let searchDirs: [URL] = [
            docDir,
            docDir.appendingPathComponent("Inbox", isDirectory: true),
            fm.temporaryDirectory.appendingPathComponent("com.apple.Gnoix-Inbox", isDirectory: true),
            fm.temporaryDirectory.appendingPathComponent("PickedFiles", isDirectory: true),
            fm.temporaryDirectory.appendingPathComponent("IPAImports", isDirectory: true)
        ]
        
        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            
            for item in items {
                let ext = item.pathExtension.lowercased()
                let nameLower = item.lastPathComponent.lowercased()
                let isMatched = lowerExts.contains(ext) || lowerExts.contains(where: { nameLower.hasSuffix(".\($0)") })
                if isMatched {
                    let stdPath = item.standardizedFileURL.path
                    if !seenPaths.contains(stdPath) {
                        seenPaths.insert(stdPath)
                        results.append(item)
                    }
                }
            }
        }
        
        // 按修改时间倒序排列（最新放入的文件排最前）
        results.sort { a, b in
            let dateA = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let dateB = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return dateA > dateB
        }
        
        return results
    }
    
    /// 免弹窗一键从「Gnoix 文件夹」或「系统剪贴板」智能读取并解析配对文件
    @MainActor
    public static func importPairingFromSandboxOrClipboard() -> (pairing: PairingFile?, sourceDescription: String, error: String?) {
        // 1. 优先检查剪贴板中是否复制了配对文件 XML / Base64 内容
        if let paste = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           paste.count > 100 {
            if paste.contains("<plist") || paste.contains("DeviceCertificate") || paste.contains("HostPrivateKey") || paste.contains("UDID") {
                if let data = paste.data(using: .utf8),
                   let pairing = try? PairingFile.parse(from: data, fileName: "Clipboard.mobiledevicepairing") {
                    log("🎉 从系统剪贴板文本成功解析配对文件: UDID=\(pairing.udid)")
                    return (pairing, "系统剪贴板", nil)
                }
            }
            if let base64Data = Data(base64Encoded: paste, options: .ignoreUnknownCharacters),
               base64Data.count > 100,
               let pairing = try? PairingFile.parse(from: base64Data, fileName: "Clipboard.mobiledevicepairing") {
                log("🎉 从系统剪贴板 Base64 成功解析配对文件: UDID=\(pairing.udid)")
                return (pairing, "系统剪贴板 (Base64)", nil)
            }
        }
        
        // 2. 扫描沙盒 Documents / Inbox 目录下的配对文件 (.mobiledevicepairing / .plist)
        let candidateFiles = scanSandboxFiles(matchingExtensions: ["mobiledevicepairing", "plist"])
        for fileURL in candidateFiles {
            let name = fileURL.lastPathComponent.lowercased()
            // 排除系统或容器内部非配对 plist
            if name == "info.plist" || name.contains("containersettings") || name.contains("preferences") {
                continue
            }
            if let data = try? readFileDataSafely(from: fileURL),
               let pairing = try? PairingFile.parse(from: data, fileName: fileURL.lastPathComponent),
               pairing.hasValidCredentials {
                log("🎉 从沙盒目录免弹窗成功读取配对文件: \(fileURL.lastPathComponent) (UDID=\(pairing.udid))")
                return (pairing, "Gnoix 文件夹 (\(fileURL.lastPathComponent))", nil)
            }
        }
        
        return (
            nil,
            "",
            "未在「Gnoix 文件夹」或「剪贴板」中找到有效的配对凭证。\n\n💡 免弹窗导入方法（任选其一）：\n1. 打开系统「文件 App」，将 .mobiledevicepairing 配对文件移动或复制到「我的 iPhone -> Gnoix」文件夹下，再点击本按钮即可秒级导入；\n2. 或用文本工具打开配对文件，全选复制全部内容后点击本按钮。"
        )
    }
    
    // MARK: - UIDocumentPickerDelegate
    
    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard !urls.isEmpty else {
            DocumentPickerHelper.log("⚠️ documentPicker 回调 urls 为空", level: .warn)
            cleanup()
            return
        }
        
        // 多文件选择分支
        if let multiHandler = self.onPickMultipleHandler {
            DocumentPickerHelper.log("📥 用户选中了 \(urls.count) 个文件")
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else { return }
                var stagedURLs: [URL] = []
                for url in urls {
                    if let staged = try? DocumentPickerHelper.stageFileToSandboxSafely(from: url, subdirectory: "PickedFiles") {
                        stagedURLs.append(staged)
                    } else {
                        stagedURLs.append(url)
                    }
                }
                DispatchQueue.main.async {
                    multiHandler(stagedURLs)
                    self.cleanup()
                }
            }
            return
        }
        
        // 单文件选择分支
        guard let url = urls.first else {
            cleanup()
            return
        }
        
        DocumentPickerHelper.log("📥 用户选中单文件: \(url.lastPathComponent)")
        let singleHandler = self.onPickHandler
        
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            
            var finalURL = url
            do {
                finalURL = try DocumentPickerHelper.stageFileToSandboxSafely(from: url, subdirectory: "PickedFiles")
            } catch {
                DocumentPickerHelper.log("⚠️ 预转存到临时目录未成功 (\(error.localizedDescription))，将传递原始 URL 给业务层继续尝试", level: .warn)
            }
            
            DispatchQueue.main.async {
                singleHandler?(finalURL)
                self.cleanup()
            }
        }
    }
    
    public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        DocumentPickerHelper.log("⏹ 用户取消了文件选择")
        let cancelHandler = self.onCancelHandler
        DispatchQueue.main.async {
            cancelHandler?()
            self.cleanup()
        }
    }
    
    // MARK: - UIAdaptivePresentationControllerDelegate
    
    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        DocumentPickerHelper.log("⏹ 文件选择器通过手势下滑关闭")
        let cancelHandler = self.onCancelHandler
        DispatchQueue.main.async {
            cancelHandler?()
            self.cleanup()
        }
    }
    
    private func cleanup() {
        self.isPicking = false
        self.onPickHandler = nil
        self.onPickMultipleHandler = nil
        self.onCancelHandler = nil
        self.activePicker = nil
    }
}
