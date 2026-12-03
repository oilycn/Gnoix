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
    @State private var fixFilePicker: Bool = true
    @State private var fixLocalNotification: Bool = false
    @State private var fixBackgroundTaskIdentifiers: Bool = false
    @State private var spoofSDK185: Bool = false
    @State private var orientationLock: Int = 0
    @State private var bypassAssertMainThread: Bool = false
    @State private var safeModeDisableTweaks: Bool = false
    @State private var selectedLanguage: String = ""
    @State private var tweakLoadReport: [[String: String]] = []
    @State private var savedBanner: Bool = false

    private let languageOptions: [(code: String, title: String)] = [
        ("", "跟随系统语言"),
        ("zh-Hans", "简体中文 (zh-Hans)"),
        ("zh-Hant", "繁體中文 (zh-Hant)"),
        ("en", "English (en)"),
        ("ja", "日本語 (ja)"),
        ("ko", "한국어 (ko)")
    ]

    public init(app: ContainerAppItem) {
        self.app = app
    }

    private var lcAppInfoURL: URL {
        app.appURL.appendingPathComponent("LCAppInfo.plist")
    }

    private func loadSettings() {
        guard let data = try? Data(contentsOf: lcAppInfoURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return
        }
        hideLiveContainer = (dict["hideLiveContainer"] as? Bool) ?? false
        doUseLCBundleId = (dict["doUseLCBundleId"] as? Bool) ?? false
        fixFilePicker = (dict["fixFilePicker"] as? Bool) ?? true
        fixLocalNotification = (dict["fixLocalNotification"] as? Bool) ?? false
        fixBackgroundTaskIdentifiers = (dict["fixBackgroundTaskIdentifiers"] as? Bool) ?? false
        let sdkVal = (dict["spoofSDKVersion"] as? NSNumber)?.uint32Value ?? 0
        spoofSDK185 = (sdkVal != 0)
        orientationLock = (dict["LCOrientationLock"] as? Int) ?? 0
        bypassAssertMainThread = (dict["bypassAssertMainThread"] as? Bool) ?? false
        safeModeDisableTweaks = (dict["GnoixUserSafeMode"] as? Bool) ?? false
        selectedLanguage = (dict["LCSelectedLanguage"] as? String) ?? (dict["selectedLanguage"] as? String) ?? ""

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let reportURL = docs
            .appendingPathComponent("Data/Application/\(app.dataUUID)/.gnoix_tweak_load_report.plist")
        if let reportData = try? Data(contentsOf: reportURL),
           let items = try? PropertyListSerialization.propertyList(from: reportData, options: [], format: nil) as? [[String: String]] {
            tweakLoadReport = items
        } else {
            tweakLoadReport = []
        }
    }

    private func saveSettings() {
        var dict: [String: Any] = [:]
        if let data = try? Data(contentsOf: lcAppInfoURL),
           let existing = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            dict = existing
        }
        dict["GnoixUserCustomCompat"] = true
        dict["hideLiveContainer"] = hideLiveContainer
        dict["GnoixUserExplicitHideLC"] = true
        dict["doUseLCBundleId"] = doUseLCBundleId
        dict["fixFilePicker"] = fixFilePicker
        dict["fixFilePickerNew"] = fixFilePicker
        dict["fixLocalNotification"] = fixLocalNotification
        dict["fixBackgroundTaskIdentifiers"] = fixBackgroundTaskIdentifiers
        if spoofSDK185 {
            dict["spoofSDKVersion"] = NSNumber(value: UInt32(0x00120500))
        } else {
            dict.removeValue(forKey: "spoofSDKVersion")
        }
        dict["LCOrientationLock"] = orientationLock
        dict["bypassAssertMainThread"] = bypassAssertMainThread
        dict["GnoixUserSafeMode"] = safeModeDisableTweaks
        dict["dontInjectTweakLoader"] = true
        dict["dontLoadTweakLoader"] = safeModeDisableTweaks
        if selectedLanguage.isEmpty {
            dict.removeValue(forKey: "LCSelectedLanguage")
            dict.removeValue(forKey: "selectedLanguage")
        } else {
            dict["LCSelectedLanguage"] = selectedLanguage
            dict["selectedLanguage"] = selectedLanguage
        }
        if let outData = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) {
            try? outData.write(to: lcAppInfoURL, options: .atomic)
        }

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

        withAnimation { savedBanner = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation { savedBanner = false }
        }
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: $hideLiveContainer) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("隐藏容器环境特征 (hideLiveContainer)")
                            Text("防止客态应用检测到自身运行在沙盒容器内，默认推荐开启。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $doUseLCBundleId) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("使用宿主 Bundle ID (doUseLCBundleId)")
                            Text("仅对强校验主进程标识的少数应用开启；微信等大型 App 请保持关闭。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $fixFilePicker) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("修复系统文件选择器 (fixFilePicker)")
                            Text("修复客态调用 UIDocumentPicker 导入导出文件时的沙盒权限问题。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $fixLocalNotification) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("修复本地通知推送 (fixLocalNotification)")
                            Text("修复客态应用发送本地定时通知与提醒在沙盒中不触发的问题。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $fixBackgroundTaskIdentifiers) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("修复后台任务标识符 (BGTask)")
                            Text("修复应用注册未知 BGTaskScheduler 标识符导致的启动闪退。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $spoofSDK185) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("伪装 iOS 18.5 SDK 版本 (spoofSDKVersion)")
                            Text("解决部分老应用在 iOS 26/27 液态玻璃界面下布局错乱、闪退或按钮无法点击。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Picker("单应用屏幕方向锁定", selection: $orientationLock) {
                        Text("跟随应用默认").tag(0)
                        Text("强制锁定竖屏").tag(1)
                        Text("强制锁定横屏").tag(2)
                    }

                    Toggle(isOn: $bypassAssertMainThread) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("绕过非主线程 UIKit 断言")
                            Text("兼容部分老引擎/游戏在后台线程触碰 UI 导致的瞬退。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle(isOn: $safeModeDisableTweaks) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("安全模式：禁用插件注入")
                            Text("临时跳过 TweakLoader，用于快速排查是否由第三方插件引发闪退。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Text("LiveContainer 兼容内核选项")
                }

                Section {
                    Picker("单应用界面语言", selection: $selectedLanguage) {
                        ForEach(languageOptions, id: \.code) { opt in
                            Text(opt.title).tag(opt.code)
                        }
                    }
                } header: {
                    Text("区域与语言覆盖")
                } footer: {
                    Text("仅对该应用独立沙盒生效，不影响宿主 Gnoix 与系统其他应用；下次启动生效。")
                }

                if let activeSession = GnoixMultitaskManager.shared.activeSession(for: app), activeSession.sceneVC.pid > 0 {
                    Section {
                        Button {
                            let pid = activeSession.sceneVC.pid
                            if let url = URL(string: "stikdebug://enable-jit?pid=\(pid)") {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Label("通过 StikDebug 一键挂载 JIT (PID: \(activeSession.sceneVC.pid))", systemImage: "bolt.circle.fill")
                        }
                    } header: {
                        Text("运行中进程快捷调试")
                    }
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
            .navigationTitle("高级兼容与诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") { saveSettings() }
                        .fontWeight(.semibold)
                }
            }
            .overlay(alignment: .bottom) {
                if savedBanner {
                    Text("✅ 兼容配置已保存，下次启动生效")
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
        }
    }
}
