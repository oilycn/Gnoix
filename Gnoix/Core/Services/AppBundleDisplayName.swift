import Foundation

/// 在签名 / 导入容器之前统一写入用户自定义的应用显示名称。
///
/// 仅改 `Info.plist` 不足以改名：iOS 会优先使用各 `*.lproj/InfoPlist.strings` 中的
/// 本地化名称，因此这里的覆盖必须同时写入主 plist 与所有含名称键的本地化表。
enum AppBundleDisplayName {
    @discardableResult
    static func applyOverride(
        _ rawName: String?,
        toAppBundle appBundle: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let name = rawName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return false }

        var changed = false
        let infoPlistURL = appBundle.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: infoPlistURL),
           var info = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
            info["CFBundleDisplayName"] = name
            info["CFBundleName"] = name
            if let output = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) {
                do {
                    try output.write(to: infoPlistURL, options: .atomic)
                    changed = true
                } catch {
                    NSLog("[AppBundleDisplayName] ⚠️ 主 Info.plist 名称写入失败: %@", error.localizedDescription)
                }
            }
        }

        if let items = try? fileManager.contentsOfDirectory(
            at: appBundle,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for lproj in items where lproj.pathExtension.lowercased() == "lproj" {
                let stringsURL = lproj.appendingPathComponent("InfoPlist.strings")
                guard let raw = try? Data(contentsOf: stringsURL),
                      var strings = (try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil)) as? [String: Any] else {
                    continue
                }
                var localChanged = false
                if strings["CFBundleDisplayName"] != nil {
                    strings["CFBundleDisplayName"] = name
                    localChanged = true
                }
                if strings["CFBundleName"] != nil {
                    strings["CFBundleName"] = name
                    localChanged = true
                }
                guard localChanged,
                      let output = try? PropertyListSerialization.data(fromPropertyList: strings, format: .xml, options: 0) else {
                    continue
                }
                do {
                    try output.write(to: stringsURL, options: .atomic)
                    changed = true
                } catch {
                    NSLog("[AppBundleDisplayName] ⚠️ %@ 名称写入失败: %@", stringsURL.path, error.localizedDescription)
                }
            }
        }

        if changed {
            NSLog("[AppBundleDisplayName] ✏️ 已同步写入主配置与本地化名称表: %@", name)
        }
        return changed
    }
}
