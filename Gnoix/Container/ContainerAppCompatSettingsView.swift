//
//  ContainerAppCompatSettingsView.swift
//  Gnoix
//
//  对齐 LiveContainer 3.x：单应用兼容开关（hideLiveContainer / doUseLCBundleId /
//  fixFilePicker / bypassAssertMainThread / dontInjectTweakLoader / 单应用语言覆盖）
//  以及插件加载状态诊断与 StikDebug JIT 快捷联动。
//

import SwiftUI
import UIKit

public struct ContainerAppCompatSettingsView: View {
    public let app: ContainerAppItem
    @Environment(\.dismiss) private var dismiss

    @State private var hideLiveContainer: Bool = false
    @State private var doUseLCBundleId: Bool = false
    @State private var fixFilePicker: Bool = false
    @State private var fixLocalNotification: Bool = false
    @State private var fixBackgroundTaskIdentifiers: Bool = false
    @State private var loadedSpoofSDKVersion: UInt32 = 0
    @State private var spoofSDK185: Bool = false
    @State private var orientationLock: Int = 0
    @State private var bypassAssertMainThread: Bool = false
    @State private var safeModeDisableTweaks: Bool = false
    @State private var selectedLanguage: String = ""
    @State private var tweakLoadReport: [[String: String]] = []
    @State private var isLoaded: Bool = false
    @State private var isSuppressingAutoSave: Bool = false
    @State private var hasPendingUnsavedChanges: Bool = false
    @State private var showDeepFixes: Bool = false
    @State private var savedBannerText: String? = nil
    @State private var bannerDismissTask: DispatchWorkItem? = nil

    private let languageOptions: [(code: String, title: String)] = [
        ("", "跟随系统语言"),
        ("zh-Hans", "简体中文"),
        ("zh-Hant", "繁體中文"),
        ("en", "English"),
        ("ja", "日本語"),
        ("ko", "한국어")
    ]

    public init(app: ContainerAppItem) {
        self.app = app
    }

    private func loadSettings() {
        isSuppressingAutoSave = true
        if let dict = GnoixContainerService.shared.readAppInfo(folderName: app.folderName) {
            hideLiveContainer = (dict["hideLiveContainer"] as? Bool) ?? false
            doUseLCBundleId = (dict["doUseLCBundleId"] as? Bool) ?? false
            fixFilePicker = (dict["fixFilePicker"] as? Bool) ?? (dict["doSymlinkInbox"] as? Bool) ?? false
            fixLocalNotification = (dict["fixLocalNotification"] as? Bool) ?? false
            fixBackgroundTaskIdentifiers = (dict["fixBackgroundTaskIdentifiers"] as? Bool) ?? false
            let sdkVal = (dict["spoofSDKVersion"] as? NSNumber)?.uint32Value ?? 0
            loadedSpoofSDKVersion = sdkVal
            spoofSDK185 = (sdkVal != 0)
            orientationLock = (dict["LCOrientationLock"] as? Int) ?? 0
            // 兼容迁移旧版误写键名 bypassAssertMainThread -> 官方 LC 键名 bypassAssertBarrierOnQueue
            bypassAssertMainThread = (dict["bypassAssertBarrierOnQueue"] as? Bool) ?? (dict["bypassAssertMainThread"] as? Bool) ?? false
            safeModeDisableTweaks = (dict["GnoixUserSafeMode"] as? Bool) ?? false
            selectedLanguage = (dict["LCSelectedLanguage"] as? String) ?? (dict["selectedLanguage"] as? String) ?? ""
        }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let reportURL = docs
            .appendingPathComponent("Data/Application/\(app.dataUUID)/.gnoix_tweak_load_report.plist")
        if let reportData = try? Data(contentsOf: reportURL),
           let items = try? PropertyListSerialization.propertyList(from: reportData, options: [], format: nil) as? [[String: String]] {
            tweakLoadReport = items
        } else {
            tweakLoadReport = []
        }

        DispatchQueue.main.async {
            self.isLoaded = true
            self.isSuppressingAutoSave = false
        }
    }

    private func saveSettings(banner: String = "已自动保存，下次启动生效", resetToDefaults: Bool = false) {
        var dict = GnoixContainerService.shared.readAppInfo(folderName: app.folderName) ?? [:]
        if resetToDefaults {
            dict.removeValue(forKey: "GnoixUserCustomCompat")
            dict.removeValue(forKey: "GnoixUserExplicitHideLC")
            loadedSpoofSDKVersion = 0
        } else {
            dict["GnoixUserCustomCompat"] = true
            dict["GnoixUserExplicitHideLC"] = true
        }
        dict["hideLiveContainer"] = hideLiveContainer
        dict["doUseLCBundleId"] = doUseLCBundleId
        dict["fixFilePicker"] = fixFilePicker
        dict["fixFilePickerNew"] = fixFilePicker
        dict["doSymlinkInbox"] = fixFilePicker
        dict["fixLocalNotification"] = fixLocalNotification
        dict["fixBackgroundTaskIdentifiers"] = fixBackgroundTaskIdentifiers
        if !resetToDefaults && spoofSDK185 {
            let value = loadedSpoofSDKVersion != 0 ? loadedSpoofSDKVersion : UInt32(0x00120500)
            dict["spoofSDKVersion"] = NSNumber(value: value)
            loadedSpoofSDKVersion = value
        } else if resetToDefaults {
            dict.removeValue(forKey: "spoofSDKVersion")
            loadedSpoofSDKVersion = 0
        } else {
            // 用户显式关闭时写 0，避免其它回退逻辑将缺失键误判为「未设置」而重新补齐
            dict["spoofSDKVersion"] = NSNumber(value: 0)
            loadedSpoofSDKVersion = 0
        }
        dict["LCOrientationLock"] = orientationLock
        dict["bypassAssertBarrierOnQueue"] = bypassAssertMainThread
        dict.removeValue(forKey: "bypassAssertMainThread")
        dict["GnoixUserSafeMode"] = safeModeDisableTweaks
        dict["dontInjectTweakLoader"] = true
        dict["dontLoadTweakLoader"] = safeModeDisableTweaks
        hasPendingUnsavedChanges = false
        if selectedLanguage.isEmpty {
            dict.removeValue(forKey: "LCSelectedLanguage")
            dict.removeValue(forKey: "selectedLanguage")
        } else {
            dict["LCSelectedLanguage"] = selectedLanguage
            dict["selectedLanguage"] = selectedLanguage
        }
        _ = GnoixContainerService.shared.writeAppInfo(folderName: app.folderName, info: dict)

        // 同步写入客态独立沙盒的全局偏好 AppleLanguages，实现单应用界面语言覆盖
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let globalPrefsURL = docs
            .appendingPathComponent("Data/Application/\(app.dataUUID)/Library/Preferences/.GlobalPreferences.plist")
        try? FileManager.default.createDirectory(at: globalPrefsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var prefs: [String: Any] = [:]
        if let d = try? Data(contentsOf: globalPrefsURL),
           let p = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any] {
            prefs = p
        }
        if selectedLanguage.isEmpty {
            prefs.removeValue(forKey: "AppleLanguages")
        } else {
            prefs["AppleLanguages"] = [selectedLanguage]
        }
        if let pData = try? PropertyListSerialization.data(fromPropertyList: prefs, format: .binary, options: 0) {
            try? pData.write(to: globalPrefsURL, options: .atomic)
        }

        bannerDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            savedBannerText = banner
        }
        let work = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.2)) {
                self.savedBannerText = nil
            }
        }
        bannerDismissTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    private func triggerAutoSaveIfReady() {
        guard isLoaded, !isSuppressingAutoSave else { return }
        hasPendingUnsavedChanges = true
        saveSettings()
    }

    private func applyScenePreset(banner: String, resetToDefaults: Bool = false, _ mutations: () -> Void) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        isSuppressingAutoSave = true
        mutations()
        DispatchQueue.main.async {
            self.isSuppressingAutoSave = false
        }
        saveSettings(banner: banner, resetToDefaults: resetToDefaults)
    }

    private func presetPill(
        title: String,
        icon: String,
        tint: Color,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .foregroundColor(isActive ? .white : tint)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(isActive ? tint : tint.opacity(0.12))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var compatChangeFingerprint: String {
        [
            hideLiveContainer ? "1" : "0",
            doUseLCBundleId ? "1" : "0",
            fixFilePicker ? "1" : "0",
            fixLocalNotification ? "1" : "0",
            fixBackgroundTaskIdentifiers ? "1" : "0",
            spoofSDK185 ? "1" : "0",
            "\(orientationLock)",
            bypassAssertMainThread ? "1" : "0",
            safeModeDisableTweaks ? "1" : "0",
            selectedLanguage
        ].joined(separator: "|")
    }

    public var body: some View {
        NavigationStack {
            Form {
                // 1. 场景化一键修复
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            presetPill(
                                title: "老应用错位/闪退",
                                icon: "sparkles.rectangle.stack.fill",
                                tint: .blue,
                                isActive: spoofSDK185 && bypassAssertMainThread
                            ) {
                                applyScenePreset(banner: "已应用「老应用错位/闪退」修复") {
                                    spoofSDK185 = true
                                    bypassAssertMainThread = true
                                }
                            }

                            presetPill(
                                title: "防容器检测",
                                icon: "eye.slash.fill",
                                tint: .purple,
                                isActive: hideLiveContainer
                            ) {
                                applyScenePreset(banner: "已开启「隐藏沙盒环境特征」") {
                                    hideLiveContainer = true
                                }
                            }

                            presetPill(
                                title: "安全排查",
                                icon: "shield.lefthalf.filled",
                                tint: .orange,
                                isActive: safeModeDisableTweaks
                            ) {
                                applyScenePreset(banner: "已开启安全模式，下次启动不加载插件") {
                                    safeModeDisableTweaks = true
                                }
                            }

                            presetPill(
                                title: "恢复默认",
                                icon: "arrow.counterclockwise",
                                tint: .secondary,
                                isActive: false
                            ) {
                                applyScenePreset(banner: "已恢复默认兼容设置", resetToDefaults: true) {
                                    hideLiveContainer = false
                                    doUseLCBundleId = false
                                    fixFilePicker = false
                                    fixLocalNotification = false
                                    fixBackgroundTaskIdentifiers = false
                                    spoofSDK185 = false
                                    orientationLock = 0
                                    bypassAssertMainThread = false
                                    safeModeDisableTweaks = false
                                    selectedLanguage = ""
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
                } header: {
                    Text("遇到问题？一键场景修复")
                } footer: {
                    Text("所有修改均会即时自动保存，下次启动应用时生效。")
                }

                // 2. 显示与语言
                Section {
                    Picker("应用独立语言", selection: $selectedLanguage) {
                        ForEach(languageOptions, id: \.code) { opt in
                            Text(opt.title).tag(opt.code)
                        }
                    }

                    // 与官方 LCAppInfo.h LCOrientationLock 枚举严格对齐：Disabled=0, Landscape=1, Portrait=2
                    Picker("屏幕方向锁定", selection: $orientationLock) {
                        Text("跟随应用默认").tag(0)
                        Text("强制锁定横屏").tag(1)
                        Text("强制锁定竖屏").tag(2)
                    }
                } header: {
                    Text("显示与语言")
                }

                // 3. 常用兼容修复
                Section {
                    Toggle(isOn: $hideLiveContainer) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("隐藏沙盒环境特征")
                            Text("防止应用检测到自身运行在沙盒容器内，避开环境检测闪退。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $spoofSDK185) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("兼容旧版界面布局（按应用原 SDK 伪装）")
                            Text("默认按应用原始构建 SDK 版本自动伪装，对齐 LiveContainer；关闭后改用当前宿主 SDK，可能影响部分应用界面或触发闪退。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $safeModeDisableTweaks) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("安全模式：临时禁用插件")
                            Text("临时跳过所有第三方插件，用于快速排查是否由插件引发闪退。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Text("常用兼容修复")
                }

                // 4. 深度修复（默认折叠）
                Section {
                    DisclosureGroup("深度修复选项", isExpanded: $showDeepFixes) {
                        Toggle(isOn: $fixFilePicker) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("修复文件导入兼容")
                                Text("仅在文件选择器无法打开/无法导入文件时开启；默认关闭，与官方 LiveContainer 一致，避免强制改写复制模式与多选行为。")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }

                        Toggle(isOn: $fixLocalNotification) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("修复本地消息提醒")
                                Text("修复应用定时通知与提醒在沙盒中不触发的问题。")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }

                        Toggle(isOn: $fixBackgroundTaskIdentifiers) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("修复后台任务闪退")
                                Text("修复应用注册未知后台刷新任务导致的启动瞬退。")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }

                        Toggle(isOn: $bypassAssertMainThread) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("绕过后台线程 UI 闪退")
                                Text("兼容部分老引擎或游戏在后台线程触碰界面导致的异常退出。")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }

                        Toggle(isOn: $doUseLCBundleId) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("使用宿主应用标识")
                                Text("仅对强校验主进程标识的少数应用开启；微信等大型 App 请保持关闭。")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("进阶选项")
                }

                Section {
                    if tweakLoadReport.isEmpty {
                        Text("暂无最近启动的插件加载记录（或未启用插件）")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(Array(tweakLoadReport.enumerated()), id: \.offset) { _, item in
                            let name = item["name"] ?? "未知插件"
                            let status = item["status"] ?? "unknown"
                            let detail = item["error"] ?? ""
                            HStack(spacing: 10) {
                                Image(systemName: status == "ok" ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                    .foregroundColor(status == "ok" ? .green : .red)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(name)
                                        .font(.system(size: 13, weight: .medium))
                                    if !detail.isEmpty {
                                        Text(detail)
                                            .font(.caption2)
                                            .foregroundColor(.red)
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text("最近一次插件加载诊断")
                }
            }
            .navigationTitle("兼容与诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        if isLoaded && !isSuppressingAutoSave && hasPendingUnsavedChanges {
                            saveSettings()
                        }
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .overlay(alignment: .bottom) {
                if let banner = savedBannerText {
                    Text("✅ \(banner)")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .shadow(radius: 6)
                        .padding(.bottom, 20)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .onAppear { loadSettings() }
            .onDisappear {
                if isLoaded && !isSuppressingAutoSave && hasPendingUnsavedChanges {
                    saveSettings()
                }
            }
            .onChange(of: compatChangeFingerprint) { _ in
                triggerAutoSaveIfReady()
            }
        }
    }
}
