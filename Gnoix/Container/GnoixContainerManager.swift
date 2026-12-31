//
//  GnoixContainerManager.swift
//  Gnoix
//
//  沙盒容器核心管理引擎 (支持免名额多开与无限制运行应用)
//

import Foundation
import UIKit
import SwiftUI
import Combine
import GnoixPluginKit
import ZIPFoundation
import Darwin
import CryptoKit

public enum ContainerAppLaunchMode: String, CaseIterable, Identifiable {
    case followGlobal
    case multitask
    case multitaskFullscreen
    case classic

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .followGlobal: return "跟随全局"
        case .multitask: return "多任务 · 浮窗"
        case .multitaskFullscreen: return "多任务 · 全屏"
        case .classic: return "经典单开 (全屏独享)"
        }
    }
}

public enum ContainerAppSortOrder: String, CaseIterable, Identifiable {
    case lastOpenedDesc
    case installDateDesc
    case installDateAsc
    case nameAsc
    case nameDesc
    case sizeDesc
    case sizeAsc
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .lastOpenedDesc:  return "上次打开"
        case .installDateDesc: return "最新安装"
        case .installDateAsc:  return "最早安装"
        case .nameAsc:         return "名称 (A-Z)"
        case .nameDesc:        return "名称 (Z-A)"
        case .sizeDesc:        return "体积从大到小"
        case .sizeAsc:         return "体积从小到大"
        case .custom:          return "自定义顺序"
        }
    }

    public var iconName: String {
        switch self {
        case .lastOpenedDesc:  return "clock.arrow.circlepath"
        case .installDateDesc: return "clock.arrow.down"
        case .installDateAsc:  return "clock.arrow.up"
        case .nameAsc:         return "textformat.abc"
        case .nameDesc:        return "textformat.123"
        case .sizeDesc:        return "internaldrive.fill"
        case .sizeAsc:         return "internaldrive"
        case .custom:          return "arrow.up.and.down.and.arrow.left.and.right"
        }
    }
}

public struct ContainerAppItem: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let bundleId: String
    public let version: String
    public let folderName: String
    public let dataUUID: String
    public let appURL: URL
    public let iconImage: UIImage?
    public let sizeString: String
    public let installedDate: Date
    public let dataDirectoryError: String?
    public let isJITEnabled: Bool

    @MainActor
    public var category: String? {
        ContainerCategoryManager.shared.category(for: id)
    }

    public var isPinned: Bool {
        let pinned = UserDefaults.standard.stringArray(forKey: GnoixContainerManager.pinnedAppsKey) ?? []
        return pinned.contains(id)
    }

    @MainActor
    public var tweaksCount: Int {
        let localCount = GnoixContainerManager.shared.getTweaks(for: self).count
        let enabledSharedCount = GnoixContainerManager.shared.enabledSharedTweakPaths(for: self).count
        let embeddedCount = GnoixContainerManager.shared.getEmbeddedTweaks(for: self).count
        return localCount + enabledSharedCount + embeddedCount
    }

    @MainActor
    public var enabledTweaksCount: Int {
        let localEnabled = GnoixContainerManager.shared.getTweaks(for: self).filter { $0.isEnabled }.count
        let enabledSharedCount = GnoixContainerManager.shared.enabledSharedTweakPaths(for: self).count
        let embeddedEnabled = GnoixContainerManager.shared.getEmbeddedTweaks(for: self).filter { $0.isEnabled }.count
        return localEnabled + enabledSharedCount + embeddedEnabled
    }

    public init(
        id: String,
        name: String,
        bundleId: String,
        version: String,
        folderName: String,
        dataUUID: String,
        appURL: URL,
        iconImage: UIImage?,
        sizeString: String,
        installedDate: Date,
        dataDirectoryError: String?,
        isJITEnabled: Bool = false
    ) {
        self.id = id
        self.name = name
        self.bundleId = bundleId
        self.version = version
        self.folderName = folderName
        self.dataUUID = dataUUID
        self.appURL = appURL
        self.iconImage = iconImage
        self.sizeString = sizeString
        self.installedDate = installedDate
        self.dataDirectoryError = dataDirectoryError
        self.isJITEnabled = isJITEnabled
    }

    public static func == (lhs: ContainerAppItem, rhs: ContainerAppItem) -> Bool {
        return lhs.id == rhs.id &&
               lhs.name == rhs.name &&
               lhs.version == rhs.version &&
               lhs.isJITEnabled == rhs.isJITEnabled &&
               lhs.isPinned == rhs.isPinned &&
               lhs.dataDirectoryError == rhs.dataDirectoryError &&
               lhs.sizeString == rhs.sizeString
    }
}

/// 沙盒容器应用挂载的 Dylib / Tweak 插件模型
public struct ContainerTweakItem: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let fileName: String
    public let fileURL: URL
    public let fileSizeString: String
    public let isEnabled: Bool
    public let modifiedDate: Date

    public init(
        id: String,
        name: String,
        fileName: String,
        fileURL: URL,
        fileSizeString: String,
        isEnabled: Bool,
        modifiedDate: Date
    ) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.fileURL = fileURL
        self.fileSizeString = fileSizeString
        self.isEnabled = isEnabled
        self.modifiedDate = modifiedDate
    }
}

public struct HostProfileCertItem: Equatable {
    public let name: String
    public let sha1: String
    public let certData: Data
    public let expirationDate: Date?

    public init(name: String, sha1: String, certData: Data, expirationDate: Date?) {
        self.name = name
        self.sha1 = sha1
        self.certData = certData
        self.expirationDate = expirationDate
    }
}

public struct ContainerCertDiagnosis: Equatable {
    public let hostTeamId: String?
    public let hostCertName: String?
    public let hostCertSHA1: String?
    public let hostCertStatus: String
    public let hostCertCount: Int
    public let hostProfileRemainingText: String

    public let p12TeamId: String?
    public let p12CertName: String?
    public let p12CertSHA1: String?
    public let p12CertStatus: String
    public let isPrivateKeyValid: Bool

    public let isConfigured: Bool
    public let isTeamIdMatched: Bool
    public let isCertMatched: Bool
    public let summary: String
    public let crashError: String?

    public init(
        hostTeamId: String? = nil,
        hostCertName: String? = nil,
        hostCertSHA1: String? = nil,
        hostCertStatus: String = "未检测",
        hostCertCount: Int = 1,
        hostProfileRemainingText: String = "未检测",
        p12TeamId: String? = nil,
        p12CertName: String? = nil,
        p12CertSHA1: String? = nil,
        p12CertStatus: String = "未配置",
        isPrivateKeyValid: Bool = false,
        isConfigured: Bool = false,
        isTeamIdMatched: Bool = false,
        isCertMatched: Bool = false,
        summary: String = "",
        crashError: String? = nil
    ) {
        self.hostTeamId = hostTeamId
        self.hostCertName = hostCertName
        self.hostCertSHA1 = hostCertSHA1
        self.hostCertStatus = hostCertStatus
        self.hostCertCount = hostCertCount
        self.hostProfileRemainingText = hostProfileRemainingText
        self.p12TeamId = p12TeamId
        self.p12CertName = p12CertName
        self.p12CertSHA1 = p12CertSHA1
        self.p12CertStatus = p12CertStatus
        self.isPrivateKeyValid = isPrivateKeyValid
        self.isConfigured = isConfigured
        self.isTeamIdMatched = isTeamIdMatched
        self.isCertMatched = isCertMatched
        self.summary = summary
        self.crashError = crashError
    }

    public static func placeholder() -> ContainerCertDiagnosis {
        let hasP12 = (UserDefaults.standard.data(forKey: UDKey.Container.certificateData)?.count ?? 0) >= 500
        return ContainerCertDiagnosis(
            hostTeamId: nil,
            hostCertName: "正在检测...",
            hostCertSHA1: nil,
            hostCertStatus: "检测中",
            hostCertCount: 1,
            hostProfileRemainingText: "检测中",
            p12TeamId: nil,
            p12CertName: hasP12 ? "免 JIT 证书" : nil,
            p12CertSHA1: nil,
            p12CertStatus: hasP12 ? "就绪" : "未配置",
            isPrivateKeyValid: hasP12,
            isConfigured: hasP12,
            isTeamIdMatched: true,
            isCertMatched: hasP12,
            summary: hasP12 ? "免 JIT 证书已就绪" : "正在加载证书状态...",
            crashError: nil
        )
    }
}

@MainActor
public final class GnoixContainerManager: ObservableObject {
    public static let shared = GnoixContainerManager()

    @Published public var installedApps: [ContainerAppItem] = []
    @Published public var isProcessing: Bool = false
    @Published public var progressText: String = ""
    @Published public var progressValue: Double = 0.0
    @Published public var alertMessage: String = ""
    @Published public var showingAlert: Bool = false

    // 证书全息诊断弹窗与崩溃错误状态
    @Published public var showingCertDiagnosisSheet: Bool = false
    @Published public var lastContainerCrashError: String? = nil

    // 应用置顶、安装日期与上次打开时间持久化
    public static let pinnedAppsKey = "GnoixContainer_PinnedAppIDs"
    private static let installDatesKey = "GnoixContainer_AppInstallDates"
    public static let lastOpenedDatesKey = "GnoixContainer_AppLastOpenedDates"
    public static let appLaunchModesKey = "GnoixContainer_AppLaunchModes"
    public static let appSortOrderKey = "GnoixContainer_AppSortOrder"
    public static let customAppOrderKey = "GnoixContainer_CustomAppOrder"
    @Published public private(set) var pinnedAppIDs: [String] = []
    @Published public private(set) var customAppOrderIDs: [String] = []
    @Published public private(set) var sortOrder: ContainerAppSortOrder = .installDateDesc
    @Published public private(set) var appLaunchModes: [String: String] = [:]
    private var lastOpenedDates: [String: Double] = [:]

    // 正在启动中的沙盒应用 ID (用于在磁贴与启动按钮上展示过渡转圈动画)
    @Published public var launchingAppId: String? = nil
    /// 静默防双击锁：不触发 SwiftUI 图标转圈遮罩，仅防止 0.2s 内重复点击同一应用
    private var inFlightLaunchAppId: String? = nil

    /// 检测当前宿主进程是否已具备真 JIT 权限 (RWX 内存可执行权限)
    nonisolated public static func isHostJITEnabled() -> Bool {
        return LCMachOHelper.isJITEnabled()
    }

    /// 内嵌的 LC universal JIT 脚本 (base64 形态)。
    /// 来源: Vendor/LiveContainer/Resources/universal.js ("Universal JIT Script, last updated 2026-03-29",
    /// 9828 bytes, sha256 086fe817349c526b414a9e9fb04892544f1658d77abf31524311220a40c7f021),
    /// 与 StikDebug 现行内置脚本逐字相同: 含 brk 校验守卫 (instr & 0xFFE0001F) == 0xD4200000
    /// 与 legacyCommands 0x68 / 0x69 / 0xf00d。
    /// 交付形态与上游一致: LCUtils.base64EncodedUniversalJITScript 同样把该脚本 base64 后,
    /// 由 LCUtils.askForJIT 以 &script-data= 原样拼入 stikjit://enable-jit URL。
    /// 未走 app 资源文件: Gnoix app target 不消费文件系统同步组, 其 Resources 阶段为显式引用清单,
    /// 新增资源文件必须改 pbxproj 才能进入 app 包, 故以内嵌常量交付; LC 核心同步刷新该脚本时需同步更新此常量。
    private static let universalJITScriptByteCount = 10558
    private static let universalJITScriptBase64: String =
        "Ly8gVW5pdmVyc2FsIEpJVCBTY3JpcHQsIGxhc3QgdXBkYXRlZCAyMDI2LTAzLTI5Ci8qCiAvLyBKSVQgInN5c2NhbGxzIgogX19h" +
        "dHRyaWJ1dGVfXygobm9pbmxpbmUsb3B0bm9uZSxuYWtlZCkpCiB2b2lkIEpJVDI2RGV0YWNoKHZvaWQpIHsKICAgICBhc20oIm1v" +
        "diB4MTYsICMwIFxuIgogICAgICAgICAiYnJrICMweGYwMGQgXG4iCiAgICAgICAgICJyZXQiKTsKIH0KIF9fYXR0cmlidXRlX18o" +
        "KG5vaW5saW5lLG9wdG5vbmUsbmFrZWQpKQogdm9pZCogSklUMjZQcmVwYXJlUmVnaW9uKHZvaWQgKmFkZHIsIHNpemVfdCBsZW4p" +
        "IHsKICAgICBhc20oIm1vdiB4MTYsICMxIFxuIgogICAgICAgICAiYnJrICMweGYwMGQgXG4iCiAgICAgICAgICJyZXQiKTsKIH0K" +
        "CiBfX2F0dHJpYnV0ZV9fKChub2lubGluZSxvcHRub25lLG5ha2VkKSkKdm9pZCBCcmVha1NlbmRKSVRTY3JpcHQoY2hhciogc2Ny" +
        "aXB0LCBzaXplX3QgbGVuKSB7CiAgICBhc20oIm1vdiB4MTYsICMyIFxuIgogICAgICAgICJicmsgIzB4ZjAwZCBcbiIKICAgICAg" +
        "ICAicmV0Iik7Cn0KICovCmNvbnN0IENNRF9ERVRBQ0ggPSAwOwpjb25zdCBDTURfUFJFUEFSRV9SRUdJT04gPSAxOwpjb25zdCBD" +
        "TURfTkVXX0JSRUFLUE9JTlRTID0gMjsKY29uc3QgY29tbWFuZHMgPSB7CiAgICBbQ01EX0RFVEFDSF06IEpJVDI2RGV0YWNoLAog" +
        "ICAgW0NNRF9QUkVQQVJFX1JFR0lPTl06IEpJVDI2UHJlcGFyZVJlZ2lvbiwKICAgIFtDTURfTkVXX0JSRUFLUE9JTlRTXTogSklU" +
        "MjZOZXdCcmVha3BvaW50cwp9Owpjb25zdCBsZWdhY3lDb21tYW5kcyA9IHsKICAgIFsweDY4XTogSklUMjZOZXdCcmVha3BvaW50" +
        "cywKICAgIFsweDY5XTogSklUMjZIYW5kbGVCcmsweDY5LAogICAgWzB4ZjAwZF06IEpJVDI2SGFuZGxlQnJrMHhmMDBkCn07Cgov" +
        "LyBMb2cgbGV2ZWxzCi8vY29uc3QgTE9HX05PTkUgPSAwOwpjb25zdCBMT0dfSU5GTyA9IDE7CmNvbnN0IExPR19WRVJCT1NFID0g" +
        "MjsKbGV0IGxvZ0xldmVsID0gTE9HX1ZFUkJPU0U7CmZ1bmN0aW9uIGxvZ192ZXJib3NlKG1zZykgewogICAgaWYgKGxvZ0xldmVs" +
        "ID49IExPR19WRVJCT1NFKSB7CiAgICAgICAgbG9nKG1zZyk7CiAgICB9Cn0KCi8vIFRvIGF2b2lkIGhhdmluZyB0byByZS1wYXJz" +
        "ZSB0aGVzZSBpbiBlYWNoIGZ1bmN0aW9uLCB3ZSBzYXZlIHNvbWUgcmVnaXN0ZXJzIGhlcmUKbGV0IHRpZCwgeDAsIHgxLCB4MTYs" +
        "IHBjOwpsZXQgZGV0YWNoZWQgPSBmYWxzZTsKbGV0IGNvbnRpbnVlc1dpdGhTaWduYWwgPSB0cnVlOwpsZXQgcGlkID0gZ2V0X3Bp" +
        "ZCgpOwpsZXQgYXR0YWNoUmVzcG9uc2UgPSBzZW5kX2NvbW1hbmQoYHZBdHRhY2g7JHtwaWQudG9TdHJpbmcoMTYpfWApOwoKbG9n" +
        "KGBwaWQgPSAke3BpZH1gKTsKbG9nKGBhdHRhY2hfcmVzcG9uc2UgPSAke2F0dGFjaFJlc3BvbnNlfWApOwogICAgCmxldCB0b3Rh" +
        "bEJyZWFrcG9pbnRzID0gMDsKbGV0IG5leHRSZXN1bWVDbWQgPSBgY2A7CndoaWxlICghZGV0YWNoZWQpIHsKICAgIGxldCBicmtS" +
        "ZXNwb25zZSA9IHNlbmRfY29tbWFuZChuZXh0UmVzdW1lQ21kKTsKICAgIG5leHRSZXN1bWVDbWQgPSBgY2A7CiAgICBpZiAoIWJy" +
        "a1Jlc3BvbnNlIHx8IGJya1Jlc3BvbnNlLnN0YXJ0c1dpdGgoIlciKSB8fCBicmtSZXNwb25zZS5zdGFydHNXaXRoKCJYIikgfHwg" +
        "YnJrUmVzcG9uc2Uuc3RhcnRzV2l0aCgiRSIpKSB7CiAgICAgICAgYnJlYWs7CiAgICB9CiAgICBsZXQgc2lnTWF0Y2ggPSAvXltU" +
        "U10oWzAtOWEtZkEtRl17Mn0pLy5leGVjKGJya1Jlc3BvbnNlKTsKICAgIGxldCBzaWdIZXggPSBzaWdNYXRjaCA/IHNpZ01hdGNo" +
        "WzFdLnRvTG93ZXJDYXNlKCkgOiAiIjsKICAgIGlmIChzaWdIZXggJiYgc2lnSGV4ICE9PSAiMDUiKSB7CiAgICAgICAgaWYgKHNp" +
        "Z0hleCA9PT0gIjExIiB8fCBzaWdIZXggPT09ICIwMiIpIHsKICAgICAgICAgICAgY29udGludWU7CiAgICAgICAgfQogICAgICAg" +
        "IGlmIChjb250aW51ZXNXaXRoU2lnbmFsKSB7CiAgICAgICAgICAgIGxldCB0aWRPbmx5TWF0Y2ggPSAvdGhyZWFkOihbMC05YS1m" +
        "QS1GXSspOy8uZXhlYyhicmtSZXNwb25zZSk7CiAgICAgICAgICAgIGxldCBzaWdUaWQgPSB0aWRPbmx5TWF0Y2ggPyB0aWRPbmx5" +
        "TWF0Y2hbMV0gOiBudWxsOwogICAgICAgICAgICBuZXh0UmVzdW1lQ21kID0gc2lnVGlkID8gYHZDb250O0Mke3NpZ0hleH06JHtz" +
        "aWdUaWR9O2NgIDogYEMke3NpZ0hleH1gOwogICAgICAgIH0KICAgICAgICBjb250aW51ZTsKICAgIH0KICAgIHRvdGFsQnJlYWtw" +
        "b2ludHMrKzsKICAgIGxvZyhgSGFuZGxpbmcgc2lnbmFsICR7dG90YWxCcmVha3BvaW50c31gKTsKICAgIGxvZ192ZXJib3NlKGBi" +
        "cmtSZXNwb25zZSA9ICR7YnJrUmVzcG9uc2V9YCk7CiAgICAKICAgIC8vIGV4dHJhY3QgdGlkLCBwYywgeDE2CiAgICBsZXQgdG1w" +
        "TWF0Y2ggPSAvVFswLTlhLWZdK3RocmVhZDooPzx0aWQ+WzAtOWEtZl0rKTsvLmV4ZWMoYnJrUmVzcG9uc2UpOwogICAgdGlkID0g" +
        "dG1wTWF0Y2ggPyB0bXBNYXRjaC5ncm91cHNbJ3RpZCddIDogbnVsbDsKICAgIHRtcE1hdGNoID0gLzIwOig/PHJlZz5bMC05YS1m" +
        "XXsxNn0pOy8uZXhlYyhicmtSZXNwb25zZSk7CiAgICBwYyA9IHRtcE1hdGNoID8gdG1wTWF0Y2guZ3JvdXBzWydyZWcnXSA6IG51" +
        "bGw7CiAgICB0bXBNYXRjaCA9IC8xMDooPzxyZWc+WzAtOWEtZl17MTZ9KTsvLmV4ZWMoYnJrUmVzcG9uc2UpOwogICAgeDE2ID0g" +
        "dG1wTWF0Y2ggPyB0bXBNYXRjaC5ncm91cHNbJ3JlZyddIDogbnVsbDsKICAgIGlmICghdGlkIHx8ICFwYyB8fCAheDE2KSB7CiAg" +
        "ICAgICAgbG9nKGBGYWlsZWQgdG8gZXh0cmFjdCByZWdpc3RlcnM6IHRpZD0ke3RpZH0sIHBjPSR7cGN9LCB4MTY9JHt4MTZ9YCk7" +
        "CiAgICAgICAgY29udGludWU7CiAgICB9CiAgICBwYyA9IGxpdHRsZUVuZGlhbkhleFN0cmluZ1RvTnVtYmVyKHBjKTsKICAgIHgx" +
        "NiA9IGxpdHRsZUVuZGlhbkhleFN0cmluZ1RvTnVtYmVyKHgxNik7CiAgICAKICAgIGxldCBpbnN0cnVjdGlvblJlc3BvbnNlID0g" +
        "c2VuZF9jb21tYW5kKGBtJHtwYy50b1N0cmluZygxNil9LDRgKTsKICAgIGxvZyhgaW5zdHJ1Y3Rpb24gYXQgcGM6ICR7aW5zdHJ1" +
        "Y3Rpb25SZXNwb25zZX1gKTsKICAgIGxldCBpbnN0clUzMiA9IGxpdHRsZUVuZGlhbkhleFRvVTMyKGluc3RydWN0aW9uUmVzcG9u" +
        "c2UpOwogICAgCiAgICAvLyBjaGVjayBpZiB0aGlzIGlzIGEgYnJrCiAgICBpZiAoKGluc3RyVTMyICYgMHhGRkUwMDAxRik+Pj4w" +
        "ICE9IDB4RDQyMDAwMDApIHsKICAgICAgICBsb2coYFNraXBwaW5nOiBpbnN0cnVjdGlvbiB3YXMgbm90IGEgYnJrICh3YXMgMHgk" +
        "e2luc3RyVTMyLnRvU3RyaW5nKDE2KX0pYCk7CiAgICAgICAgaWYgKGNvbnRpbnVlc1dpdGhTaWduYWwpIHsKICAgICAgICAgICAg" +
        "bGV0IHNpZ251bSA9IC9eVCg/PHNpZz5bYS16MC05O117Mn0pLy5leGVjKGJya1Jlc3BvbnNlKTsKICAgICAgICAgICAgc2lnbnVt" +
        "ID0gc2lnbnVtID8gc2lnbnVtLmdyb3Vwc1snc2lnJ10gOiBudWxsOwogICAgICAgICAgICBpZiAoIXNpZ251bSkgewogICAgICAg" +
        "ICAgICAgICAgbG9nKGBGYWlsZWQgdG8gZXh0cmFjdCBzaWduYWwgbnVtYmVyOiAke3NpZ251bX1gKTsKICAgICAgICAgICAgICAg" +
        "IGNvbnRpbnVlOwogICAgICAgICAgICB9CiAgICAgICAgICAgIGxvZyhgQ29udGludWluZyB3aXRoIHNpZ25hbCAweCR7c2lnbnVt" +
        "fWApOwogICAgICAgICAgICBuZXh0UmVzdW1lQ21kID0gYHZDb250O0Mke3NpZ251bX06JHt0aWR9O2NgOwogICAgICAgIH0KICAg" +
        "ICAgICBjb250aW51ZTsKICAgIH0KICAgIAogICAgbGV0IGJya0ltbWVkaWF0ZSA9IGV4dHJhY3RCcmtJbW1lZGlhdGUoaW5zdHJV" +
        "MzIpOwogICAgbG9nKGBCUksgaW1tZWRpYXRlOiAweCR7YnJrSW1tZWRpYXRlLnRvU3RyaW5nKDE2KX0gKCR7YnJrSW1tZWRpYXRl" +
        "fSlgKTsKICAgIGlmIChsZWdhY3lDb21tYW5kc1ticmtJbW1lZGlhdGVdICE9IHVuZGVmaW5lZCkgewogICAgICAgIC8vIHdoZW4g" +
        "d2UgZmluZCBhIHZhbGlkIGJyayBpbW1lZGlhdGUgY29tbWFuZCwgcGFyc2UgeDAgYW5kIHgxCiAgICAgICAgdG1wTWF0Y2ggPSAv" +
        "MDA6KD88cmVnPlswLTlhLWZdezE2fSk7Ly5leGVjKGJya1Jlc3BvbnNlKTsKICAgICAgICB4MCA9IHRtcE1hdGNoID8gdG1wTWF0" +
        "Y2guZ3JvdXBzWydyZWcnXSA6IG51bGw7CiAgICAgICAgdG1wTWF0Y2ggPSAvMDE6KD88cmVnPlswLTlhLWZdezE2fSk7Ly5leGVj" +
        "KGJya1Jlc3BvbnNlKTsKICAgICAgICB4MSA9IHRtcE1hdGNoID8gdG1wTWF0Y2guZ3JvdXBzWydyZWcnXSA6IG51bGw7CiAgICAg" +
        "ICAgaWYgKCF4MCB8fCAheDEpIHsKICAgICAgICAgICAgbG9nKGBGYWlsZWQgdG8gZXh0cmFjdCByZWdpc3RlcnM6IHgwPSR7eDB9" +
        "LCB4MT0ke3gxfWApOwogICAgICAgICAgICBjb250aW51ZTsKICAgICAgICB9CiAgICAgICAgeDAgPSBsaXR0bGVFbmRpYW5IZXhT" +
        "dHJpbmdUb051bWJlcih4MCk7CiAgICAgICAgeDEgPSBsaXR0bGVFbmRpYW5IZXhTdHJpbmdUb051bWJlcih4MSk7CiAgICAgICAg" +
        "CiAgICAgICAgLy8ganVtcCBvdmVyIGJyawogICAgICAgIGxldCBwY1BsdXM0ID0gbnVtYmVyVG9MaXR0bGVFbmRpYW5IZXhTdHJp" +
        "bmcocGMgKyA0bik7CiAgICAgICAgbGV0IHBjUGx1czRSZXNwb25zZSA9IHNlbmRfY29tbWFuZChgUDIwPSR7cGNQbHVzNH07dGhy" +
        "ZWFkOiR7dGlkfTtgKTsKICAgICAgICBsb2coYHBjUGx1czRSZXNwb25zZSA9ICR7cGNQbHVzNFJlc3BvbnNlfWApOwogICAgICAg" +
        "IAogICAgICAgIC8vIGRpc3BhdGNoIGJyay1pbW1lZGlhdGUgY29tbWFuZAogICAgICAgIGNvbnN0IGNvbW1hbmQgPSBsZWdhY3lD" +
        "b21tYW5kc1ticmtJbW1lZGlhdGVdOwogICAgICAgIGNvbW1hbmQoYnJrUmVzcG9uc2UpOwogICAgfSBlbHNlIHsKICAgICAgICBs" +
        "b2coYFNraXBwaW5nIGJyZWFrcG9pbnQ6IGJyayBpbW1lZGlhdGUgMHgke2Jya0ltbWVkaWF0ZS50b1N0cmluZygxNil9IHdhcyBu" +
        "b3QgaGFuZGxlZCBieSB0aGlzIHNjcmlwdC4gWW91IGNvdWxkIGFkZCBpdCBieSBldmFsdWF0aW5nIGxlZ2FjeUNvbW1hbmRzWzB4" +
        "JHticmtJbW1lZGlhdGUudG9TdHJpbmcoMTYpfV0gPSB5b3VyRnVuY3Rpb247YCk7CiAgICAgICAgY29udGludWU7CiAgICB9Cn0K" +
        "CmZ1bmN0aW9uIEpJVDI2RGV0YWNoKCkgewogICAgbGV0IGRldGFjaFJlc3BvbnNlID0gc2VuZF9jb21tYW5kKGBEYCk7CiAgICBs" +
        "b2dfdmVyYm9zZShgZGV0YWNoUmVzcG9uc2UgPSAke2RldGFjaFJlc3BvbnNlfWApOwogICAgZGV0YWNoZWQgPSB0cnVlOwp9Cgov" +
        "LyBicmsgMHg2OApmdW5jdGlvbiBKSVQyNk5ld0JyZWFrcG9pbnRzKGJya1Jlc3BvbnNlKSB7CiAgICBsZXQgaW5zdHJ1Y3Rpb25S" +
        "ZXNwb25zZSA9IHNlbmRfY29tbWFuZChgbSR7cGMudG9TdHJpbmcoMTYpfSw0YCk7CiAgICBsb2coYGluc3RydWN0aW9uIGF0IHBj" +
        "OiAke2luc3RydWN0aW9uUmVzcG9uc2V9YCk7CiAgICBsZXQgaW5zdHJVMzIgPSBsaXR0bGVFbmRpYW5IZXhUb1UzMihpbnN0cnVj" +
        "dGlvblJlc3BvbnNlKTsKICAgIGxldCBicmtJbW1lZGlhdGUgPSBleHRyYWN0QnJrSW1tZWRpYXRlKGluc3RyVTMyKTsKICAgIAog" +
        "ICAgbGV0IG1lbVJlc3BvbnNlID0gc2VuZF9jb21tYW5kKGBtJHt4MC50b1N0cmluZygxNil9LCR7eDF9YCk7CgogICAgbGV0IHNj" +
        "cmlwdFRleHQgPSBoZXhUb0FzY2lpKG1lbVJlc3BvbnNlKTsKICAgIGxvZ192ZXJib3NlKGBTY3JpcHQgdGV4dDogJHtzY3JpcHRU" +
        "ZXh0fWApOwoKICAgIGNvbnN0IHJlcyA9IHJ1blNjcmlwdEFuZENhcHR1cmUoc2NyaXB0VGV4dCk7CiAgICBpZiAocmVzLm9rKSB7" +
        "CiAgICAgICAgbG9nKCdTY3JpcHQgc3VjY2VlZGVkOicsIHJlcy52YWx1ZSk7CiAgICB9IGVsc2UgewogICAgICAgIGxvZygnU2Ny" +
        "aXB0IGZhaWxlZDonLCByZXMubmFtZSwgcmVzLm1lc3NhZ2UpOwogICAgICAgIGxvZyhyZXMuc3RhY2spOwogICAgfQp9CgovLyBi" +
        "cmsgMHg2OQpmdW5jdGlvbiBKSVQyNkhhbmRsZUJyazB4NjkoYnJrUmVzcG9uc2UpIHsKICAgIC8vIGluIHRoZSBvbGQgc2NyaXB0" +
        "IHdlIGNob3NlIDB4NjksIHNvIG5vdyB3ZSBjaGVjayBoZXJlIGFuZCByZXR1cm4gZXJyb3IKICAgIC8vIGlmIHlvdSB3aXNoIHRv" +
        "IGtlZXAgdXNpbmcgdGhpcywgeW91IGNhbiBzZXQgeW91ciBvd24gaGFuZGxlciBsaWtlIGBsZWdhY3lDb21tYW5kc1sweDY5XSA9" +
        "IHlvdXJIYW5kbGVyO2AgdXNpbmcgQnJlYWtTZW5kSklUU2NyaXB0CiAgICBsb2coYEVycm9yOiBJdCBzZWVtcyB5b3UgYXJlIHVz" +
        "aW5nIGxlZ2FjeSBicmVha3BvaW50IDB4NjkuIFBsZWFzZSBzZXQgeW91ciBsZWdhY3kgaGFuZGxlciB1c2luZyBcYGxlZ2FjeUNv" +
        "bW1hbmRzWzB4NjldID0geW91ckhhbmRsZXI7XGAgb3IgbWlncmF0ZSB0byB1bml2ZXJzYWwgaml0Y2FsbHMgdG8gdXNlIHRoaXMg" +
        "c2NyaXB0LiBUaGUgZnVuY3Rpb24gd2lsbCBub3cgcmV0dXJuIDB4RTAwMDAwNjkuYCk7CiAgICBsZXQgcHV0WDBSZXNwb25zZSA9" +
        "IHNlbmRfY29tbWFuZChgUDA9RTAwMDAwNjk7dGhyZWFkOiR7dGlkfTtgKTsKICAgIGxvZyhgcHV0WDBSZXNwb25zZSA9ICR7cHV0" +
        "WDBSZXNwb25zZX1gKTsKfQoKLy8gYnJrIDB4ZjAwZApmdW5jdGlvbiBKSVQyNkhhbmRsZUJyazB4ZjAwZChicmtSZXNwb25zZSkg" +
        "ewogICAgLy8gZGlzcGF0Y2ggY29tbWFuZCB2aWEgeDE2CiAgICBjb25zdCBjb21tYW5kID0gY29tbWFuZHNbeDE2XTsKICAgIGlm" +
        "IChjb21tYW5kID09PSB1bmRlZmluZWQpIHsKICAgICAgICBsb2coYFVua25vd24gY29tbWFuZCAke3gxNi50b1N0cmluZygxNil9" +
        "YCk7CiAgICAgICAgcmV0dXJuOwogICAgfQogICAgbG9nKGBJbnZva2luZyBjb21tYW5kICR7eDE2LnRvU3RyaW5nKDE2KX1gKTsK" +
        "ICAgIGNvbW1hbmQoYnJrUmVzcG9uc2UpOwp9CgpmdW5jdGlvbiBKSVQyNlByZXBhcmVSZWdpb24oYnJrUmVzcG9uc2UpIHsKICAg" +
        "IGxldCBpbnN0cnVjdGlvblJlc3BvbnNlID0gc2VuZF9jb21tYW5kKGBtJHtwYy50b1N0cmluZygxNil9LDRgKTsKICAgIGxvZyhg" +
        "aW5zdHJ1Y3Rpb24gYXQgcGM6ICR7aW5zdHJ1Y3Rpb25SZXNwb25zZX1gKTsKICAgIGxldCBpbnN0clUzMiA9IGxpdHRsZUVuZGlh" +
        "bkhleFRvVTMyKGluc3RydWN0aW9uUmVzcG9uc2UpOwogICAgbGV0IGJya0ltbWVkaWF0ZSA9IGV4dHJhY3RCcmtJbW1lZGlhdGUo" +
        "aW5zdHJVMzIpOwogICAgCiAgICBpZiAoeDAgPT0gMG4gJiYgeDEgPT0gMG4pIHsKICAgICAgICByZXR1cm47CiAgICB9CgogICAg" +
        "bGV0IGppdFBhZ2VBZGRyZXNzID0geDA7CiAgICBpZiAoeDAgPT0gMG4pIHsKICAgICAgICBsZXQgcmVxdWVzdFJYUmVzcG9uc2Ug" +
        "PSBzZW5kX2NvbW1hbmQoYF9NJHt4MS50b1N0cmluZygxNil9LHJ4YCk7CiAgICAgICAgbG9nX3ZlcmJvc2UoYHJlcXVlc3RSWFJl" +
        "c3BvbnNlID0gJHtyZXF1ZXN0UlhSZXNwb25zZX1gKTsKICAgICAgICAKICAgICAgICBpZiAoIXJlcXVlc3RSWFJlc3BvbnNlIHx8" +
        "IHJlcXVlc3RSWFJlc3BvbnNlLmxlbmd0aCA9PT0gMCkgewogICAgICAgICAgICBsb2coYEZhaWxlZCB0byBhbGxvY2F0ZSBSWCBt" +
        "ZW1vcnlgKTsKICAgICAgICAgICAgcmV0dXJuOwogICAgICAgIH0KICAgICAgICAKICAgICAgICBqaXRQYWdlQWRkcmVzcyA9IEJp" +
        "Z0ludChgMHgke3JlcXVlc3RSWFJlc3BvbnNlfWApOwogICAgICAgIGxvZyhgQWxsb2NhdGVkIEpJVCBwYWdlIGF0IGFkZHJlc3M6" +
        "IDB4JHtqaXRQYWdlQWRkcmVzcy50b1N0cmluZygxNil9YCk7CiAgICB9CgogICAgbGV0IHByZXBhcmVKSVRQYWdlUmVzcG9uc2Ug" +
        "PSBwcmVwYXJlX21lbW9yeV9yZWdpb24oaml0UGFnZUFkZHJlc3MsIHgxKTsKICAgIGxvZyhgcHJlcGFyZUpJVFBhZ2VSZXNwb25z" +
        "ZSA9ICR7cHJlcGFyZUpJVFBhZ2VSZXNwb25zZX1gKTsKCiAgICBsZXQgcHV0WDBSZXNwb25zZSA9IHNlbmRfY29tbWFuZChgUDA9" +
        "JHtudW1iZXJUb0xpdHRsZUVuZGlhbkhleFN0cmluZyhqaXRQYWdlQWRkcmVzcyl9O3RocmVhZDoke3RpZH07YCk7CiAgICBsb2co" +
        "YHB1dFgwUmVzcG9uc2UgPSAke3B1dFgwUmVzcG9uc2V9YCk7Cn0KCi8vIHV0aWxpdGllcwpmdW5jdGlvbiBsaXR0bGVFbmRpYW5I" +
        "ZXhTdHJpbmdUb051bWJlcihoZXhTdHIpIHsKICAgIGNvbnN0IGJ5dGVzID0gW107CiAgICBmb3IgKGxldCBpID0gMDsgaSA8IGhl" +
        "eFN0ci5sZW5ndGg7IGkgKz0gMikgewogICAgICAgIGJ5dGVzLnB1c2gocGFyc2VJbnQoaGV4U3RyLnN1YnN0cihpLCAyKSwgMTYp" +
        "KTsKICAgIH0KICAgIGxldCBudW0gPSAwbjsKICAgIGZvciAobGV0IGkgPSA0OyBpID49IDA7IGktLSkgewogICAgICAgIG51bSA9" +
        "IChudW0gPDwgOG4pIHwgQmlnSW50KGJ5dGVzW2ldKTsKICAgIH0KICAgIHJldHVybiBudW07Cn0KCmZ1bmN0aW9uIG51bWJlclRv" +
        "TGl0dGxlRW5kaWFuSGV4U3RyaW5nKG51bSkgewogICAgY29uc3QgYnl0ZXMgPSBbXTsKICAgIGZvciAobGV0IGkgPSAwOyBpIDwg" +
        "NTsgaSsrKSB7CiAgICAgICAgYnl0ZXMucHVzaChOdW1iZXIobnVtICYgMHhGRm4pKTsKICAgICAgICBudW0gPj49IDhuOwogICAg" +
        "fQogICAgd2hpbGUgKGJ5dGVzLmxlbmd0aCA8IDgpIHsKICAgICAgICBieXRlcy5wdXNoKDApOwogICAgfQogICAgcmV0dXJuIGJ5" +
        "dGVzLm1hcChiID0+IGIudG9TdHJpbmcoMTYpLnBhZFN0YXJ0KDIsICcwJykpLmpvaW4oJycpOwp9CgpmdW5jdGlvbiBsaXR0bGVF" +
        "bmRpYW5IZXhUb1UzMihoZXhTdHIpIHsKICAgIHJldHVybiBwYXJzZUludChoZXhTdHIubWF0Y2goLy4uL2cpLnJldmVyc2UoKS5q" +
        "b2luKCcnKSwgMTYpOwp9CgpmdW5jdGlvbiBleHRyYWN0QnJrSW1tZWRpYXRlKHUzMikgewogICAgcmV0dXJuICh1MzIgPj4gNSkg" +
        "JiAweEZGRkY7Cn0KCmZ1bmN0aW9uIGhleFRvQXNjaWkoaGV4U3RyKSB7CiAgICBsZXQgc3RyID0gJyc7CiAgICBmb3IgKGxldCBp" +
        "ID0gMDsgaSA8IGhleFN0ci5sZW5ndGg7IGkgKz0gMikgewogICAgICAgIGNvbnN0IGJ5dGUgPSBwYXJzZUludChoZXhTdHIuc3Vi" +
        "c3RyKGksIDIpLCAxNik7CiAgICAgICAgaWYgKGJ5dGUgPT09IDApIGJyZWFrOwogICAgICAgIHN0ciArPSBTdHJpbmcuZnJvbUNo" +
        "YXJDb2RlKGJ5dGUpOwogICAgfQogICAgcmV0dXJuIHN0cjsKfQoKZnVuY3Rpb24gcnVuU2NyaXB0QW5kQ2FwdHVyZShzY3JpcHRU" +
        "ZXh0KSB7CiAgICB0cnkgewogICAgICAgIGNvbnN0IHZhbHVlID0gZXZhbChzY3JpcHRUZXh0KTsKICAgICAgICByZXR1cm4geyBv" +
        "azogdHJ1ZSwgdmFsdWUgfTsKICAgIH0gY2F0Y2ggKGVycikgewogICAgICAgIHJldHVybiB7CiAgICAgICAgICAgIG9rOiBmYWxz" +
        "ZSwKICAgICAgICAgICAgbmFtZTogZXJyICYmIGVyci5uYW1lLAogICAgICAgICAgICBtZXNzYWdlOiBlcnIgJiYgZXJyLm1lc3Nh" +
        "Z2UsCiAgICAgICAgICAgIHN0YWNrOiBlcnIgJiYgZXJyLnN0YWNrCiAgICAgICAgfTsKICAgIH0KfQoKLy8gRm9yIG1ha2luZyB5" +
        "b3VyIG93biBzY3JpcHQgLyBhZGRpbmcgeW91ciBvd24gYnJlYWtwb2ludHMuIHlvdSBjYW4gc2VuZCB0aGlzIHN0cmluZyB0byBC" +
        "cmVha1NlbmRKSVRTY3JpcHQgYW5kIGl0J2xsIGFkZCBpdCBmb3IgYW55IHN1YnNlcXVlbnQgYnJlYWtwb2ludHMKLy8geDAsIHgx" +
        "LCB4MTYsIHBjIGFuZCB0aWQgYXJlIGdsb2JhbCB2YXJpYWJsZXMuIElmIHlvdSBuZWVkIG1vcmUgcmVnaXN0ZXJzLCBwYXJzZSB0" +
        "aGVtIGxpa2U6Ci8vIHRtcE1hdGNoID0gLzAyOig/PHJlZz5bMC05YS1mXXsxNn0pOy8uZXhlYyhicmtSZXNwb25zZSk7IC8vIHgy" +
        "Ci8vIGxldCB4MiA9IHRtcE1hdGNoID8gdG1wTWF0Y2guZ3JvdXBzWydyZWcnXSA6IG51bGw7Ci8vIGlmICgheDIpIHsKLy8gICAg" +
        "IGxvZyhgRmFpbGVkIHRvIGV4dHJhY3QgcmVnaXN0ZXJzOiB4Mj0ke3gyfWApOwovLyAgICAgcmV0dXJuOwovLyB9Ci8vIHgyID0g" +
        "bGl0dGxlRW5kaWFuSGV4U3RyaW5nVG9OdW1iZXIoeDIpOwovLwovKgpjb21tYW5kc1szXSA9IHdvd0JyZWFrUG9pbnQ7CgpmdW5j" +
        "dGlvbiB3b3dCcmVha1BvaW50KGJyZWtwb2ludCkgewogICAgbGV0IGluc3RydWN0aW9uUmVzcG9uc2UgPSBzZW5kX2NvbW1hbmQo" +
        "YG0ke3BjLnRvU3RyaW5nKDE2KX0sNGApOwogICAgbG9nKGBpbnN0cnVjdGlvbiBhdCBwYzogJHtpbnN0cnVjdGlvblJlc3BvbnNl" +
        "fWApOwogICAgbGV0IGluc3RyVTMyID0gbGl0dGxlRW5kaWFuSGV4VG9VMzIoaW5zdHJ1Y3Rpb25SZXNwb25zZSk7CiAgICBsZXQg" +
        "YnJrSW1tZWRpYXRlID0gZXh0cmFjdEJya0ltbWVkaWF0ZShpbnN0clUzMik7CiAgICAKICAgIGlmICh4MCA9PSAwbiAmJiB4MSA9" +
        "PSAwbikgewogICAgICAgIHJldHVybjsKICAgIH0KCiAgICBsZXQgaml0UGFnZUFkZHJlc3MgPSB4MDsKICAgIGxldCBwcmVwYXJl" +
        "SklUUGFnZVJlc3BvbnNlID0gcHJlcGFyZV9tZW1vcnlfcmVnaW9uKGppdFBhZ2VBZGRyZXNzLCB4MSk7CiAgICBsb2coYHByZXBh" +
        "cmVKSVRQYWdlUmVzcG9uc2UgPSAke3ByZXBhcmVKSVRQYWdlUmVzcG9uc2V9YCk7CgogICAgbGV0IHB1dFgwUmVzcG9uc2UgPSBz" +
        "ZW5kX2NvbW1hbmQoYFAwPSR7bnVtYmVyVG9MaXR0bGVFbmRpYW5IZXhTdHJpbmcoaml0UGFnZUFkZHJlc3MpfTt0aHJlYWQ6JHt0" +
        "aWR9O2ApOwogICAgbG9nKGBwdXRYMFJlc3BvbnNlID0gJHtwdXRYMFJlc3BvbnNlfWApOwp9CiovCg=="

    private static func buildJITEnablerURL(scheme: String, bundleId: String, queryName: String?, queryValue: String?) -> String? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "enable-jit"
        var items = [URLQueryItem(name: "bundle-id", value: bundleId)]
        if let queryName, let queryValue, !queryValue.isEmpty {
            items.append(URLQueryItem(name: queryName, value: queryValue))
        }
        components.queryItems = items
        return components.string
    }

    /// 唤起外部 JIT 激活器 (StikDebug，仅在缺少配对文件或扩展时作为回退路径)
    public static func openJITEnabler(type: String = "stikjit", completion: ((Bool) -> Void)? = nil) {
        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        let isTXM = ProcessInfo.processInfo.gnoixHasTXM
        var candidates: [String] = []

        if isTXM {
            if let u1 = buildJITEnablerURL(scheme: "stikdebug", bundleId: hostBundleId, queryName: "script-data", queryValue: universalJITScriptBase64) {
                candidates.append(u1)
            }
            if let u2 = buildJITEnablerURL(scheme: "stikjit", bundleId: hostBundleId, queryName: "script-data", queryValue: universalJITScriptBase64) {
                candidates.append(u2)
            }
            NSLog("[JIT] 外部回退移交: script-data (内置优化 universal.js, %d bytes)", universalJITScriptByteCount)
            if let f1 = buildJITEnablerURL(scheme: "stikdebug", bundleId: hostBundleId, queryName: "script-name", queryValue: "universal.js") {
                candidates.append(f1)
            }
            if let f2 = buildJITEnablerURL(scheme: "stikjit", bundleId: hostBundleId, queryName: "script-name", queryValue: "universal.js") {
                candidates.append(f2)
            }
        }

        candidates.append(contentsOf: [
            "stikdebug://enable-jit?bundle-id=\(hostBundleId)",
            "stikjit://enable-jit?bundle-id=\(hostBundleId)",
            "stikdebug://",
            "stikjit://"
        ])

        // 去重保持优先级顺序
        var seen = Set<String>()
        let uniqueCandidates = candidates.filter { seen.insert($0).inserted }
        tryOpenNext(candidates: uniqueCandidates, index: 0, completion: completion)
    }

    /// 日志脱敏: script-data 候选 URL 内嵌整份脚本的 base64, 打印时截断以免日志爆炸
    private static func redactedCandidateForLog(_ candidate: String) -> String {
        guard let range = candidate.range(of: "&script-data=") else { return candidate }
        return String(candidate[..<range.lowerBound]) + "&script-data=<redacted>"
    }

    private static func tryOpenNext(candidates: [String], index: Int, completion: ((Bool) -> Void)?) {
        guard index < candidates.count else {
            NSLog("[JIT] ⚠️ 所有候选 JIT 调度地址均无法直接唤起")
            DispatchQueue.main.async {
                completion?(false)
            }
            return
        }
        guard let url = URL(string: candidates[index]) else {
            tryOpenNext(candidates: candidates, index: index + 1, completion: completion)
            return
        }
        let displayCandidate = redactedCandidateForLog(candidates[index])

        NSLog("[JIT] 正在尝试唤起目标激活器: %@", displayCandidate)
        UIApplication.shared.open(url, options: [:]) { success in
            if success {
                NSLog("[JIT] ✅ 成功调起 JIT 激活器: %@", displayCandidate)
                DispatchQueue.main.async {
                    completion?(true)
                }
            } else {
                NSLog("[JIT] 无法调起 %@，尝试下一个备选...", displayCandidate)
                tryOpenNext(candidates: candidates, index: index + 1, completion: completion)
            }
        }
    }

    // MARK: - 一键激活 JIT
    public func enableJITSelf() async -> (success: Bool, message: String) {
        if Self.isHostJITEnabled() {
            return (true, "宿主 JIT 已经处于激活状态！")
        }
        if let pairing = AutoSignManager.shared.pairingFile {
            do {
                try await GnoixDeveloperDiskImageManager.shared.ensureMounted(pairing: pairing)
                try await SideRemoteInstallerService.shared.enableJIT(pid: getpid(), pairing: pairing)
                return (true, "已通过端内调试通道成功激活宿主原生 JIT！")
            } catch {
                NSLog("[GnoixContainer] ⚠️ 端内激活宿主 JIT 失败 (%@)，回退外部 JIT 激活器...", error.localizedDescription)
            }
        }
        Self.openJITEnabler(type: "stikjit")
        return (true, "正在唤起 JIT 激活器进行挂载...")
    }

    /// 容器应用安装主目录: ~/Documents/Applications/
    public var applicationsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let appsDir = docs.appendingPathComponent("Applications", isDirectory: true)
        if !FileManager.default.fileExists(atPath: appsDir.path) {
            try? FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)
        }
        return appsDir
    }

    /// 容器应用沙盒数据存储目录: ~/Documents/Data/Application/
    public var dataDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dataDir = docs.appendingPathComponent("Data/Application", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dataDir.path) {
            try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        }
        return dataDir
    }

    // MARK: - JITLess 模式证书状态与配置

    public var currentAppleID: String {
        let saved = SigningBackendRegistry.shared.current.getSavedAppleID() ?? ""
        if !saved.isEmpty { return saved }
        return AutoSignManager.shared.config.appleID
    }

    public var hasJITLessCertificate: Bool {
        // 读取主存储前先自愈（证书专题第 4 步）：UD 被清但 Keychain 镜像还在时先恢复，避免误判「无证书」
        Self.ensureMainCertificateStoreHealed()
        if let data = UserDefaults.standard.data(forKey: UDKey.Container.certificateData) {
            // 严格验证：P12 必须大于 500 字节且以 ASN.1 0x30 头部起始，避免坏数据或误选文本文件污染
            if data.count >= 500 && data.first == 0x30 {
                return true
            } else {
                Self.backupCurrentCertificateToPrevSlot()
                UserDefaults.standard.removeObject(forKey: UDKey.Container.certificateData)
                UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePassword)
            }
        }
        if let creds = SigningEngine.shared.getActiveCustomSigningCredentialsData(),
           Self.isCustomP12CompatibleWithHost(p12Data: creds.p12Data, password: creds.password) {
            saveJITLessCertificate(p12Data: creds.p12Data, password: creds.password)
            return true
        }
        return false
    }

    /// 检查用户导入的独立 P12 是否与当前宿主团队/签名证书匹配（避免将第三方桌面 P12 误当成沙盒免 JIT 证书）
    private static func isCustomP12CompatibleWithHost(p12Data: Data, password: String) -> Bool {
        guard p12Data.count >= 500, p12Data.first == 0x30,
              ZSignBridge.verifyP12Data(p12Data, password: password) else {
            return false
        }
        let (hostTeamId, _, hostCertSHA1s) = getHostProvisioningProfileInfo()
        let (cTeam, _, cSHA1) = getP12CertificateInfo(p12Data: p12Data, password: password)
        if let hTeam = hostTeamId, !hTeam.isEmpty {
            guard cTeam == hTeam else { return false }
        }
        if !hostCertSHA1s.isEmpty {
            let normalizedSet = Set(hostCertSHA1s.map { $0.uppercased().replacingOccurrences(of: ":", with: "") })
            let normalizedCert = (cSHA1 ?? "").uppercased().replacingOccurrences(of: ":", with: "")
            guard normalizedSet.contains(normalizedCert) else { return false }
        }
        return true
    }

    // MARK: - 证书与描述文件诊断内存缓存 (消除高频主线程 OpenSSL / Keychain 重复 I/O)
    nonisolated(unsafe) private static let diagnosisCacheLock = NSLock()
    nonisolated(unsafe) private static var cachedHostProfileKey: String = ""
    nonisolated(unsafe) private static var cachedHostProfileDetails: (teamId: String?, certItems: [HostProfileCertItem], profileExpirationDate: Date?)? = nil
    nonisolated(unsafe) private static var cachedHostProfileInfo: (teamId: String?, certNames: [String], certSHA1s: Set<String>)? = nil
    nonisolated(unsafe) private static var cachedDiagnosisKey: String = ""
    nonisolated(unsafe) private static var cachedDiagnosisResult: ContainerCertDiagnosis? = nil
    nonisolated(unsafe) private static var lastDiagnosisCalculationTime: TimeInterval = 0

    nonisolated public static func invalidateDiagnosisCache() {
        diagnosisCacheLock.lock()
        cachedHostProfileKey = ""
        cachedHostProfileDetails = nil
        cachedHostProfileInfo = nil
        cachedDiagnosisKey = ""
        cachedDiagnosisResult = nil
        lastDiagnosisCalculationTime = 0
        diagnosisCacheLock.unlock()
    }

    /// 从宿主 App 的 embedded.mobileprovision 解析当前运行环境的真实开发者证书完整清单 (优先选取沙盒中最新续签的 Profile，带文件指纹级内存缓存)
    nonisolated public static func getHostProvisioningProfileDetails() -> (teamId: String?, certItems: [HostProfileCertItem], profileExpirationDate: Date?) {
        let fm = FileManager.default
        var candidateURLs: [URL] = []

        // 1. 优先读取 Bundle.main 内置描述文件 (宿主 App 当前运行所绑定的真实权威描述文件)
        if let bundleURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") {
            candidateURLs.append(bundleURL)
        }
        candidateURLs.append(Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision"))

        // 2. 检查输出缓存目录中的 embedded.mobileprovision
        let outputDir = SigningEngine.shared.getOutputIPADirectory()
        candidateURLs.append(outputDir.appendingPathComponent("embedded.mobileprovision"))

        // 3. 检查沙盒内导出的描述文件
        if let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let pDir = docsDir.appendingPathComponent("ProvisioningProfiles")
            candidateURLs.append(pDir.appendingPathComponent("Gnoix_latest.mobileprovision"))
            candidateURLs.append(pDir.appendingPathComponent("Gnoix.mobileprovision"))
            if let files = try? fm.contentsOfDirectory(at: pDir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) {
                let sorted = files.filter { $0.pathExtension == "mobileprovision" }.sorted {
                    let d1 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date.distantPast
                    let d2 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date.distantPast
                    return d1 > d2
                }
                candidateURLs.append(contentsOf: sorted)
            }
        }

        // 去重并提取候选列表
        var seenPaths = Set<String>()
        var validCandidates: [(url: URL, plist: [String: Any], expDate: Date)] = []
        for url in candidateURLs where fm.fileExists(atPath: url.path) {
            let normalized = url.resolvingSymlinksInPath().path
            if seenPaths.contains(normalized) { continue }
            seenPaths.insert(normalized)

            guard let data = try? Data(contentsOf: url),
                  let plistData = SigningEngine.shared.extractPlistFromMobileProvision(data),
                  let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
                  let exp = plist["ExpirationDate"] as? Date else {
                continue
            }

            // 严格过滤：必须包含 application-identifier 且精确匹配当前宿主 Bundle ID，严禁其它应用的描述文件串扰！
            let hostBundleID = (Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix").lowercased()
            guard let entitlements = plist["Entitlements"] as? [String: Any],
                  let appID = entitlements["application-identifier"] as? String else {
                continue
            }
            let teamID = (plist["TeamIdentifier"] as? [String])?.first ?? ""
            var cleanID = appID
            if !teamID.isEmpty && cleanID.hasPrefix("\(teamID).") {
                cleanID = String(cleanID.dropFirst(teamID.count + 1))
            }
            let low = cleanID.lowercased()
            guard low == hostBundleID || hostBundleID.contains(low) || low.contains(hostBundleID) else {
                continue
            }
            validCandidates.append((url: url, plist: plist, expDate: exp))
        }

        // 核心：若有多个描述文件，优先选取到期时间最晚（最新签发续签）的一份！
        validCandidates.sort { $0.expDate > $1.expDate }

        guard let best = validCandidates.first else {
            return (nil, [], nil)
        }

        let chosenURL = best.url
        let plist = best.plist
        let profileExpDate = best.expDate
        let teamId = (plist["TeamIdentifier"] as? [String])?.first

        let attrs = try? fm.attributesOfItem(atPath: chosenURL.path)
        let modTime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let fileSize = (attrs?[.size] as? Int) ?? 0
        let cacheKey = "\(chosenURL.path)|\(Int(modTime))|\(fileSize)|\(profileExpDate.timeIntervalSince1970)"

        diagnosisCacheLock.lock()
        if cacheKey == cachedHostProfileKey, let hit = cachedHostProfileDetails {
            diagnosisCacheLock.unlock()
            return hit
        }
        diagnosisCacheLock.unlock()

        var items: [HostProfileCertItem] = []
        if let devCerts = plist["DeveloperCertificates"] as? [Data] {
            for cData in devCerts {
                let sha1 = Insecure.SHA1.hash(data: cData).map { String(format: "%02x", $0) }.joined().lowercased()
                var name = "Apple Development"
                if let cert = SecCertificateCreateWithData(nil, cData as CFData) {
                    if let summary = SecCertificateCopySubjectSummary(cert) as String? {
                        name = summary
                    }
                }
                let expDate = ZSignBridge.getCertExpirationDate(fromDERData: cData)
                items.append(HostProfileCertItem(name: name, sha1: sha1, certData: cData, expirationDate: expDate))
            }
        }
        let res = (teamId, items, profileExpDate)
        diagnosisCacheLock.lock()
        cachedHostProfileKey = cacheKey
        cachedHostProfileDetails = res
        diagnosisCacheLock.unlock()
        return res
    }

    /// 兼容旧版调用的证书摘要方法
    nonisolated public static func getHostProvisioningProfileInfo() -> (teamId: String?, certNames: [String], certSHA1s: Set<String>) {
        let details = getHostProvisioningProfileDetails()
        let names = details.certItems.map { $0.name }
        let sha1s = Set(details.certItems.map { $0.sha1 })
        return (details.teamId, names, sha1s)
    }

    /// 纯原生 Security 探测 P12 密码，完全无噪音，不触发 OpenSSL 报错
    nonisolated public static func findValidPassword(for p12Data: Data, preferredPass: String? = nil) -> String? {
        var candidates: [String] = []
        if let p = preferredPass { candidates.append(p) }
        candidates.append(contentsOf: ["password", "", "123456", "sidestore", "altstore", "apple"])
        var seen = Set<String>()
        for pass in candidates {
            if seen.contains(pass) { continue }
            seen.insert(pass)
            var items: CFArray?
            let options = [kSecImportExportPassphrase as String: pass]
            var status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
            if status == -26275 /* errSecDecode: 现代 OpenSSL 3 AES-256-CBC 格式 */ {
                if let legacy = try? ZSignBridge.convertToLegacyP12Data(p12Data, password: pass) {
                    status = SecPKCS12Import(legacy as CFData, options as CFDictionary, &items)
                }
            }
            if status == errSecSuccess || ZSignBridge.verifyP12Data(p12Data, password: pass) {
                return pass
            }
        }
        return nil
    }

    /// 从 PKCS#12 数据中提取证书信息与 SHA1 指纹
    nonisolated public static func getP12CertificateInfo(p12Data: Data, password: String) -> (teamId: String?, certName: String?, certSHA1: String?) {
        var effectiveData = p12Data
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: password]
        var status = SecPKCS12Import(effectiveData as CFData, options as CFDictionary, &items)
        if status == -26275 /* errSecDecode: 现代 OpenSSL 3 AES-256-CBC 格式 */ {
            if let legacyData = try? ZSignBridge.convertToLegacyP12Data(effectiveData, password: password) {
                effectiveData = legacyData
                status = SecPKCS12Import(legacyData as CFData, options as CFDictionary, &items)
            }
        }
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first else {
            if let team = ZSignBridge.getTeamId(fromP12Data: p12Data, password: password) {
                let openSSLSHA1 = ZSignBridge.getCertSHA1(fromP12Data: p12Data, password: password)?.lowercased()
                return (team, "Apple Development (\(team))", openSSLSHA1)
            }
            return (nil, nil, nil)
        }

        var secCert: SecCertificate?
        if let identity = first[kSecImportItemIdentity as String] {
            // SecPKCS12Import 返回的 identity 一定是 SecIdentity，转换不会失败
            let secIdentity = identity as! SecIdentity
            SecIdentityCopyCertificate(secIdentity, &secCert)
        } else if let chain = first[kSecImportItemCertChain as String] as? [SecCertificate], let firstCert = chain.first {
            secCert = firstCert
        }

        guard let cert = secCert else {
            let fallbackTeam = ZSignBridge.getTeamId(fromP12Data: p12Data, password: password)
            let fallbackSHA1 = ZSignBridge.getCertSHA1(fromP12Data: p12Data, password: password)?.lowercased()
            return (fallbackTeam, fallbackTeam != nil ? "Apple Development (\(fallbackTeam!))" : nil, fallbackSHA1)
        }
        let certData = SecCertificateCopyData(cert) as Data
        let sha1 = Insecure.SHA1.hash(data: certData).map { String(format: "%02x", $0) }.joined().lowercased()
        let certName = SecCertificateCopySubjectSummary(cert) as String?

        // 严格从 X.509 证书 Subject 的 Organizational Unit (OU) 提取真正的 Apple Developer Team ID (如 10 位大写字母数字)
        var teamId = extractTeamID(fromCertData: certData)
        if teamId == nil || teamId?.isEmpty == true {
            teamId = ZSignBridge.getTeamId(fromP12Data: p12Data, password: password)
        }

        return (teamId, certName, sha1)
    }

    /// 从原始 X.509 证书 DER 字节流中精准提取 Subject OU (Apple 开发者固定10位 Team ID)
    nonisolated public static func extractTeamID(fromCertData certData: Data) -> String? {
        let ouOID = Data([0x55, 0x04, 0x0B])
        var searchPos = 0
        while searchPos < certData.count {
            guard let range = certData.range(of: ouOID, options: [], in: searchPos..<certData.count) else {
                break
            }
            let nextIndex = range.upperBound
            if nextIndex + 2 <= certData.count {
                let tag = certData[nextIndex]
                let length = Int(certData[nextIndex + 1])
                if (tag == 0x0C || tag == 0x13) && length == 10 && nextIndex + 2 + length <= certData.count {
                    let sub = certData.subdata(in: (nextIndex + 2)..<(nextIndex + 2 + length))
                    if let str = String(data: sub, encoding: .utf8),
                       str.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil {
                        return str
                    }
                }
            }
            searchPos = range.upperBound
        }
        return nil
    }

    /// 核心诊断函数：比对宿主当前运行证书与沙盒免 JIT 证书的一致性 (带指纹级内存缓存，消除 UI 渲染卡顿)
    nonisolated public func diagnoseCertificate() -> ContainerCertDiagnosis {
        Self.diagnosisCacheLock.lock()
        let now = Date().timeIntervalSince1970
        if let cached = Self.cachedDiagnosisResult, (now - Self.lastDiagnosisCalculationTime) < 30.0 {
            Self.diagnosisCacheLock.unlock()
            return cached
        }

        // 关键性能守护：如果在主线程渲染中调用且尚未有诊断缓存，绝不在主线程做 OpenSSL P12 暴力解密和 ASN.1 探测！
        if Thread.isMainThread {
            if let cached = Self.cachedDiagnosisResult {
                Self.diagnosisCacheLock.unlock()
                return cached
            }
            Self.diagnosisCacheLock.unlock()

            DispatchQueue.global(qos: .utility).async { [weak self] in
                _ = self?.diagnoseCertificate()
                DispatchQueue.main.async {
                    self?.objectWillChange.send()
                }
            }
            return ContainerCertDiagnosis.placeholder()
        }
        Self.diagnosisCacheLock.unlock()

        let (hostTeamId, hostCertItems, profileExpDate) = Self.getHostProvisioningProfileDetails()
        let hostCertSHA1s = Set(hostCertItems.map { $0.sha1.lowercased() })

        let crashErr = UserDefaults.standard.string(forKey: UDKey.Container.lastReportedError)
            ?? UserDefaults.standard.string(forKey: "error")

        guard let p12Data = UserDefaults.standard.data(forKey: UDKey.Container.certificateData),
              p12Data.count >= 500 && p12Data.first == 0x30 else {
            let firstItem = hostCertItems.first
            let hostCertStatus: String = {
                guard let item = firstItem else { return "未检测到证书" }
                if let exp = item.expirationDate, exp < Date() { return "⚠️ 已过期" }
                let rev = ZSignBridge.checkCertRevocation(withDERData: item.certData)
                if let isRev = rev["isRevoked"] as? Bool, isRev { return "❌ 已被吊销" }
                if let exp = item.expirationDate {
                    let d = max(0, Int(ceil(exp.timeIntervalSince(Date()) / 86400.0)))
                    return "✅ 正常活跃 (未吊销 · 剩余 \(d) 天)"
                }
                return "✅ 正常活跃 (未吊销)"
            }()
            let profRem: String = {
                guard let exp = profileExpDate else { return "无描述文件" }
                if exp < Date() { return "已到期" }
                let diff = Calendar.current.dateComponents([.day, .hour], from: Date(), to: exp)
                return "\(diff.day ?? 0)天\(diff.hour ?? 0)小时"
            }()
            return ContainerCertDiagnosis(
                hostTeamId: hostTeamId,
                hostCertName: firstItem?.name ?? "未知宿主证书",
                hostCertSHA1: firstItem?.sha1,
                hostCertStatus: hostCertStatus,
                hostCertCount: hostCertItems.count,
                hostProfileRemainingText: profRem,
                p12TeamId: nil,
                p12CertName: nil,
                p12CertSHA1: nil,
                p12CertStatus: "未配置",
                isPrivateKeyValid: false,
                isConfigured: false,
                isTeamIdMatched: false,
                isCertMatched: false,
                summary: "未配置免 JIT 证书",
                crashError: crashErr
            )
        }

        let storedPass = Self.loadJITLessCertificatePassword()
        let hostActualLeafSHA1: String? = Bundle.main.executablePath
            .flatMap { ZSignBridge.getMachOLeafCertSHA1(atPath: $0)?.lowercased() }
            .flatMap { $0.isEmpty ? nil : $0 }
        let diagCacheKey = "\(hostTeamId ?? "")|\(hostActualLeafSHA1 ?? "")|\(hostCertSHA1s.sorted().joined(separator: ","))|\(p12Data.count)|\(p12Data.prefix(32).base64EncodedString())|\(storedPass)|\(crashErr ?? "")"

        Self.diagnosisCacheLock.lock()
        if diagCacheKey == Self.cachedDiagnosisKey, let cached = Self.cachedDiagnosisResult {
            Self.diagnosisCacheLock.unlock()
            return cached
        }
        Self.diagnosisCacheLock.unlock()

        let validPass = Self.findValidPassword(for: p12Data, preferredPass: storedPass)
        let p12Pass = validPass ?? storedPass
        if let matched = validPass, matched != storedPass {
            // 自动自愈密码差异，消除 OpenSSL PKCS12_parse:mac verify failure 报错（不再写 Documents/pass.txt）
            UserDefaults.standard.set(matched, forKey: UDKey.Container.certificatePassword)
            Self.syncJITLessCertificatePasswordToKeychain(matched)
        }

        let (p12TeamId, p12CertName, p12CertSHA1) = Self.getP12CertificateInfo(p12Data: p12Data, password: p12Pass)

        // 关键防御：使用原生验证后的密码验证私钥可用性，防止密码错误降级为 Ad-Hoc 导致 dlopen 报 errno=1
        let isPrivateKeyValid = (validPass != nil) && ZSignBridge.verifyP12Data(p12Data, password: p12Pass)

        let isTeamIdMatched: Bool
        if let hTeam = hostTeamId, let pTeam = p12TeamId, !hTeam.isEmpty, !pTeam.isEmpty {
            isTeamIdMatched = (hTeam == pTeam)
        } else if hostTeamId != nil && (p12TeamId == nil || p12TeamId!.isEmpty) {
            isTeamIdMatched = false
        } else {
            isTeamIdMatched = true
        }

        let isSHA1Matched = (p12CertSHA1 != nil && hostCertSHA1s.contains(p12CertSHA1!.lowercased()))
        let isLeafCertMatched: Bool
        if let leaf = hostActualLeafSHA1, let pSha = p12CertSHA1, !pSha.isEmpty {
            isLeafCertMatched = (leaf.caseInsensitiveCompare(pSha) == .orderedSame)
        } else {
            isLeafCertMatched = true
        }

        // 核心对齐：优先展示宿主可执行文件真实签名的叶证书项，避免在描述文件含多张证书时误用沙盒 P12 顶替宿主指纹
        var leafItem: HostProfileCertItem? = nil
        if let leaf = hostActualLeafSHA1 {
            leafItem = hostCertItems.first(where: { $0.sha1.caseInsensitiveCompare(leaf) == .orderedSame })
        }
        var matchedItem: HostProfileCertItem? = nil
        if let pSha = p12CertSHA1 {
            matchedItem = hostCertItems.first(where: { $0.sha1.caseInsensitiveCompare(pSha) == .orderedSame })
        }
        let targetItem = leafItem ?? matchedItem ?? hostCertItems.first
        let hostCertName = targetItem?.name ?? "未知宿主证书"
        let hostSHA1 = hostActualLeafSHA1 ?? targetItem?.sha1

        // 宿主描述文件 (Profile) 剩余时间
        let hostProfileRemainingText: String = {
            guard let exp = profileExpDate else { return "无描述文件" }
            let nowDate = Date()
            if exp < nowDate { return "已到期" }
            let diff = Calendar.current.dateComponents([.day, .hour], from: nowDate, to: exp)
            let d = diff.day ?? 0
            let h = diff.hour ?? 0
            return d > 0 ? "\(d)天\(h)小时" : "\(max(1, h))小时"
        }()

        // 宿主证书状态评估 (是否吊销 / 是否到期)
        let hostCertStatus: String = {
            guard let item = targetItem else { return "未检测到证书" }
            let nowDate = Date()
            if let exp = item.expirationDate, exp < nowDate {
                let f = DateFormatter()
                f.dateFormat = "yyyy-MM-dd"
                return "⚠️ 已过期 (于 \(f.string(from: exp)) 到期)"
            }
            let revDict = ZSignBridge.checkCertRevocation(withDERData: item.certData)
            if let isRevoked = revDict["isRevoked"] as? Bool, isRevoked {
                return "❌ 已被吊销 (Revoked: 证书已被苹果撤销)"
            }
            if let exp = item.expirationDate {
                let days = max(0, Int(ceil(exp.timeIntervalSince(nowDate) / 86400.0)))
                return "✅ 正常活跃 (未吊销 · 剩余 \(days) 天)"
            }
            return "✅ 正常活跃 (未吊销)"
        }()

        // 沙盒 P12 证书状态评估 (是否吊销 / 是否到期)
        let p12CertStatus: String = {
            let nowDate = Date()
            let expDate = ZSignBridge.getCertExpirationDate(fromP12Data: p12Data, password: p12Pass)
            if let exp = expDate, exp < nowDate {
                let f = DateFormatter()
                f.dateFormat = "yyyy-MM-dd"
                return "⚠️ 已过期 (于 \(f.string(from: exp)) 到期)"
            }
            if let matched = matchedItem {
                let revDict = ZSignBridge.checkCertRevocation(withDERData: matched.certData)
                if let isRevoked = revDict["isRevoked"] as? Bool, isRevoked {
                    return "❌ 已被吊销 (Revoked: 证书已被苹果撤销)"
                }
            }
            if let exp = expDate {
                let days = max(0, Int(ceil(exp.timeIntervalSince(nowDate) / 86400.0)))
                return "✅ 正常活跃 (未吊销 · 剩余 \(days) 天)"
            }
            return "✅ 正常活跃 (未吊销)"
        }()

        // 核心安全防御：不仅 Team ID 必须一致，私钥还必须能被有效解密，且证书指纹 (SHA1) 必须同源
        let isCertMatched: Bool
        let summary: String

        if !isPrivateKeyValid {
            isCertMatched = false
            summary = "免 JIT 证书私钥无法解密 (密码错误或私钥缺失)"
        } else if let hTeam = hostTeamId, let pTeam = p12TeamId, !hTeam.isEmpty, !pTeam.isEmpty, hTeam != pTeam {
            isCertMatched = false
            summary = "Team ID 错配：宿主[\(hTeam)] 与 沙盒[\(pTeam)] 属于不同开发者账号"
        } else if !isLeafCertMatched, let leaf = hostActualLeafSHA1, let pSha = p12CertSHA1 {
            isCertMatched = false
            summary = "证书指纹不同源 (同 Team 不同签名证书)：宿主由外部/Xcode 证书 [\(leaf.prefix(8).uppercased())] 签名，沙盒 P12 为 [\(pSha.prefix(8).uppercased())]，请执行「重签宿主 App」覆盖对齐"
        } else if !hostCertSHA1s.isEmpty && !isSHA1Matched {
            // 核心痛点：同属一个 Team，但宿主是由外部工具安装签名的，沙盒内 P12 属于另外签发的证书公私钥
            isCertMatched = false
            summary = "证书指纹不同源 (同 Team 不同证书)：宿主由外部工具签名，沙盒私钥非同一证书"
        } else {
            isCertMatched = true
            let activeTeam = hostTeamId ?? p12TeamId ?? "已就绪"
            summary = "宿主与免 JIT 证书完全匹配 (Team: \(activeTeam))"
        }

        // 避免在 UI 频繁刷新（如安装进度变动）时重复高频刷屏日志
        Self.logDiagnosisThrottled(
            hostTeamId: hostTeamId,
            p12TeamId: p12TeamId,
            hostLeafSHA1: hostActualLeafSHA1,
            hostCertSHA1s: hostCertSHA1s,
            p12CertSHA1: p12CertSHA1,
            isPrivateKeyValid: isPrivateKeyValid,
            summary: summary
        )

        let result = ContainerCertDiagnosis(
            hostTeamId: hostTeamId,
            hostCertName: hostCertName,
            hostCertSHA1: hostSHA1,
            hostCertStatus: hostCertStatus,
            hostCertCount: hostCertItems.count,
            hostProfileRemainingText: hostProfileRemainingText,
            p12TeamId: p12TeamId,
            p12CertName: p12CertName,
            p12CertSHA1: p12CertSHA1,
            p12CertStatus: p12CertStatus,
            isPrivateKeyValid: isPrivateKeyValid,
            isConfigured: true,
            isTeamIdMatched: isTeamIdMatched,
            isCertMatched: isCertMatched,
            summary: summary,
            crashError: crashErr
        )
        Self.diagnosisCacheLock.lock()
        Self.cachedDiagnosisKey = diagCacheKey
        Self.cachedDiagnosisResult = result
        Self.lastDiagnosisCalculationTime = Date().timeIntervalSince1970
        Self.diagnosisCacheLock.unlock()
        return result
    }

    nonisolated(unsafe) private static var lastLogSummary: String = ""

    nonisolated private static func logDiagnosisThrottled(
        hostTeamId: String?,
        p12TeamId: String?,
        hostLeafSHA1: String?,
        hostCertSHA1s: Set<String>,
        p12CertSHA1: String?,
        isPrivateKeyValid: Bool,
        summary: String
    ) {
        let key = "\(hostTeamId ?? "")_\(hostLeafSHA1 ?? "")_\(p12CertSHA1 ?? "")_\(isPrivateKeyValid)_\(summary)"
        guard key != lastLogSummary else { return }
        lastLogSummary = key
        NSLog("[ContainerCertDiagnosis] 🔍 比对详情: 宿主TeamId=%@, 沙盒TeamId=%@, 宿主实签Leaf-SHA1=%@, 宿主Profile-SHA1列表=[%@], 沙盒P12-SHA1=%@, 私钥有效=%d, 最终判定=%@",
              hostTeamId ?? "nil", p12TeamId ?? "nil", hostLeafSHA1 ?? "nil", hostCertSHA1s.joined(separator: ", "), p12CertSHA1 ?? "nil", isPrivateKeyValid ? 1 : 0, summary)
    }

    /// 核心检测：检查启动或恢复时是否有上次容器闪退报错（如 dlopen errno=1 代码签名无效），若有则自动呼出全息诊断面板
    public func checkAndShowDiagnosisIfNeeded() {
        guard !showingCertDiagnosisSheet else { return }
        let lastErr = UserDefaults.standard.string(forKey: UDKey.Container.lastReportedError)
            ?? UserDefaults.standard.string(forKey: "error")
        if let err = lastErr, !err.isEmpty {
            if err.contains("code signature invalid") || err.contains("errno=1") {
                self.lastContainerCrashError = err
                // 清理标志，避免每次普通切前台重复弹窗
                UserDefaults.standard.removeObject(forKey: UDKey.Container.lastReportedError)
                UserDefaults.standard.removeObject(forKey: "error")
                // 延迟 0.6 秒确保界面完全稳定呈现后再弹出，避免与其它 Sheet 冲突
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    if !self.showingCertDiagnosisSheet {
                        self.showingCertDiagnosisSheet = true
                    }
                }
                return
            }
        }
    }

    /// 从系统钥匙串中检索 SideStore / AltStore 或其他侧载工具写入的免 JIT 签名证书及私钥 (纯离线，零网络)
    public static func searchKeychainForSigningCertificate() -> (p12Data: Data, password: String)? {
        let candidateAccounts = ["signingCertificate", "ALTCertificate", "SideStoreSigningCertificate", "LiveContainerSigningCertificate"]
        let candidatePasswords = ["password", "", "123456", "sidestore", "altstore"]

        for account in candidateAccounts {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll
            ]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess {
                let items: [Data]
                if let arr = result as? [Data] {
                    items = arr
                } else if let single = result as? Data {
                    items = [single]
                } else {
                    items = []
                }

                for data in items {
                    guard data.count >= 500, data.first == 0x30 else { continue }
                    for pass in candidatePasswords {
                        // 关键对齐：使用 OpenSSL 真正验证密码合法性，彻底杜绝 PKCS12_parse:mac verify failure 导致的空私钥 Ad-Hoc 降级
                        guard ZSignBridge.verifyP12Data(data, password: pass) else { continue }
                        let (team, certName, _) = getP12CertificateInfo(p12Data: data, password: pass)
                        if team != nil || certName != nil {
                            NSLog("[GnoixContainer] 🔍 从 Keychain (account: %@) 成功提取免 JIT 证书: %@ (Team: %@)", account, certName ?? "开发者证书", team ?? "未知")
                            return (p12Data: data, password: pass)
                        }
                    }
                }
            }
        }

        // 扩展扫描：遍历 Keychain 中的所有通用密码项，查找符合 PKCS#12 二进制规范且含私钥的凭证
        let broadQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var broadResult: CFTypeRef?
        if SecItemCopyMatching(broadQuery as CFDictionary, &broadResult) == errSecSuccess,
           let list = broadResult as? [[String: Any]] {
            for item in list {
                guard let data = item[kSecValueData as String] as? Data,
                      data.count >= 500, data.first == 0x30 else { continue }
                for pass in candidatePasswords {
                    guard ZSignBridge.verifyP12Data(data, password: pass) else { continue }
                    let (team, certName, _) = getP12CertificateInfo(p12Data: data, password: pass)
                    if team != nil || certName != nil {
                        let acct = item[kSecAttrAccount as String] as? String ?? "item"
                        NSLog("[GnoixContainer] 🔍 从 Keychain 通用项 (%@) 提取有效免 JIT 证书: %@ (Team: %@)", acct, certName ?? "开发者证书", team ?? "未知")
                        return (p12Data: data, password: pass)
                    }
                }
            }
        }
        return nil
    }

    /// 从 SideStore 发起免 JIT 证书快速导入 (遵循 SideStore / LiveContainer 官方 URL Scheme 协议，纯本地零网络)
    @MainActor
    public func importCertificateFromSideStore() {
        let callbackTemplate = "gnoix://certificate?cert=$(BASE64_CERT)&password=$(PASSWORD)"
        let encodedCallback = callbackTemplate.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let sidestoreURLString = "sidestore://certificate?callback_template=\(encodedCallback)"
        guard let url = URL(string: sidestoreURLString) else { return }

        UIApplication.shared.open(url, options: [:]) { success in
            if !success {
                self.alertMessage = "未检测到可用开发证书。\n\n请在【自签】页面登录 Apple ID 自动获取，或使用【导入 P12 证书】直接选取您的开发证书。".localized
                self.showingAlert = true
            }
        }
    }

    /// 一键同步证书：不做前置本地/会话检索操作，直接重签并覆盖重装宿主，一步完成免 JIT 证书同源对齐
    @discardableResult
    @MainActor
    public func syncCertificateWithAutoHostResignFallback(forceRefresh: Bool = false) async -> (success: Bool, message: String) {
        self.isProcessing = true
        self.progressText = "正在直接重签并重装宿主以同步免 JIT 证书..."
        self.progressValue = 0.3
        NSLog("[GnoixContainer] 🚀 免 JIT 同步证书：直接执行一键重签并覆盖重装宿主...")

        LoopbackVPNManager.shared.refreshStatus()

        let dynamicVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let hostApp = AutoSignManager.shared.sideloadedApps.first(where: { $0.isHostApp })
            ?? SideloadedApp(bundleID: Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix", appName: "Gnoix", version: dynamicVersion, isHostApp: true)

        let resignRes = await AutoSignManager.shared.resignAndInstallApp(hostApp)
        self.isProcessing = false

        if resignRes.success {
            Self.invalidateDiagnosisCache()
            return (true, "🎉 证书对齐完成！已直接重签并覆盖重装宿主至桌面。\n\n💡 请完全退出并重新打开 Gnoix 即可全面生效免 JIT 功能！")
        } else {
            return (false, "重装宿主提示: \(resignRes.message)")
        }
    }

    /// 纯本地优先、零网络依赖同步免 JIT 证书 (对齐官方 LiveContainer 离线机制，彻底杜绝 Anisette 服务器报错)
    @discardableResult
    @MainActor
    public func syncCertificateFromAppleID(forceRefresh: Bool = false, silent: Bool = false) async -> (success: Bool, message: String) {
        if !silent {
            self.isProcessing = true
            self.progressText = "正在检索本地免 JIT 证书与配对私钥..."
            self.progressValue = 0.2
        }
        defer {
            if !silent {
                self.isProcessing = false
            }
        }

        // 若用户主动触发强制刷新 (forceRefresh)，先清空旧缓存与所有容器应用的旧签名标签，防止死锁复用旧错误凭据
        if forceRefresh {
            Self.invalidateDiagnosisCache()
            Self.backupCurrentCertificateToPrevSlot()
            UserDefaults.standard.removeObject(forKey: UDKey.Container.certificateData)
            UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePassword)
            let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            try? FileManager.default.removeItem(at: docsDir.appendingPathComponent("cert.p12"))
            try? FileManager.default.removeItem(at: docsDir.appendingPathComponent("pass.txt"))
            invalidateAllContainerSignatures()
            NSLog("[GnoixContainer] 🔄 用户主动触发强制对齐，已彻底清理本地免 JIT 旧缓存")
        }

        let (hostTeamId, _, hostCertSHA1s) = Self.getHostProvisioningProfileInfo()

        // ── 关键：容器签名证书必须与「宿主描述文件里的证书」完全同源（SHA1 一致）──
        // LiveContainer 的做法是：宿主已用某张证书签好，然后只把**这张证书**的 P12
        // 同步进来用于给容器 App 重签，所以永远不会出现"宿主反过来要配合沙盒"的情况。
        // 我们之前只比对 Team ID，会接受同 Team 但不同证书的 P12，
        // 结果容器签名证书 != 宿主签名证书 → 子进程加载被系统拒绝 → 只能把宿主重签成
        // 那张证书（这就是你看到的"宿主反而要去同步成沙盒的"）。
        // 这里改为：只接受 SHA1 命中宿主描述文件的证书；同 Team 不同证书一律拒绝。
        func normalizedSHA1(_ raw: String?) -> String {
            (raw ?? "").uppercased().replacingOccurrences(of: ":", with: "")
        }
        let hostSHA1Set = Set(hostCertSHA1s.map { normalizedSHA1($0) })
        func certMatchesHost(_ sha1: String?) -> Bool {
            guard !hostSHA1Set.isEmpty else { return true }   // 取不到宿主证书时保持旧行为
            return hostSHA1Set.contains(normalizedSHA1(sha1))
        }

        // 1. 第一优先级：从系统 Keychain 检索 SideStore / AltStore 留存的真实签名证书 (纯本地，无需联网)
        if let (keychainData, keychainPass) = Self.searchKeychainForSigningCertificate() {
            if ZSignBridge.verifyP12Data(keychainData, password: keychainPass) {
                let (kcTeam, kcName, kcSHA1) = Self.getP12CertificateInfo(p12Data: keychainData, password: keychainPass)
                let isTeamMatch = (hostTeamId != nil && !hostTeamId!.isEmpty && kcTeam == hostTeamId)
                if isTeamMatch && certMatchesHost(kcSHA1) {
                    saveJITLessCertificate(p12Data: keychainData, password: keychainPass)
                    invalidateAllContainerSignatures()
                    self.progressValue = 1.0
                    return (true, "🎉 成功从系统 Keychain 快速读取并同步免 JIT 证书 (\(kcName ?? "开发者证书") - Team: \(kcTeam ?? "未知"))！")
                }
            }
        }

        // 第 3 批 hotd0g：Documents/cert.p12 + pass.txt 明文轨已停写并删除，不再读取。

        // 3. 第三优先级：若非强制刷新，检查 UserDefaults 中持久化的有效免 JIT 证书
        if !forceRefresh {
            if let cached = UserDefaults.standard.data(forKey: UDKey.Container.certificateData),
               cached.count >= 500 && cached.first == 0x30 {
                let kcPass = Self.loadJITLessCertificatePassword()
                let cachedPass = kcPass.isEmpty ? (UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword) ?? "") : kcPass
                if ZSignBridge.verifyP12Data(cached, password: cachedPass) {
                    let (cachedTeam, cachedName, cachedSHA1) = Self.getP12CertificateInfo(p12Data: cached, password: cachedPass)
                    let isTeamMatch = (hostTeamId == nil || hostTeamId!.isEmpty || cachedTeam == hostTeamId)
                    if isTeamMatch && certMatchesHost(cachedSHA1) {
                        saveJITLessCertificate(p12Data: cached, password: cachedPass)
                        invalidateAllContainerSignatures()
                        self.progressValue = 1.0
                        return (true, "🎉 成功同步本地已存免 JIT 证书 (\(cachedName ?? "开发证书") - Team: \(cachedTeam ?? "就绪"))！")
                    }
                }
            }
        }

        // 4. 第四优先级：检查 Gnoix 自定义证书库 (SigningEngine.shared / Vault 内存凭证)
        if let creds = SigningEngine.shared.getActiveCustomSigningCredentialsData(),
           creds.p12Data.count >= 500 {
            let p12Data = creds.p12Data
            if ZSignBridge.verifyP12Data(p12Data, password: creds.password) {
                let (cTeam, cName, cSHA1) = Self.getP12CertificateInfo(p12Data: p12Data, password: creds.password)
                if (hostTeamId == nil || hostTeamId!.isEmpty || cTeam == hostTeamId) && certMatchesHost(cSHA1) {
                    saveJITLessCertificate(p12Data: p12Data, password: creds.password)
                    invalidateAllContainerSignatures()
                    self.progressValue = 1.0
                    return (true, "🎉 成功从自签证书库同步免 JIT 证书 (\(cName ?? "独立证书") - Team: \(cTeam ?? "未知"))！")
                }
            }
        }

        // 5. 第五优先级：如果用户在 AppleAuthService 中登录了会话，直接复用官方会话获取并严格验证
        if AppleAuthService.shared.getStoredSessionToken() != nil {
            if !silent {
                self.progressText = "正在通过 Apple 开发者已登录会话同步免 JIT 证书..."
                self.progressValue = 0.6
            }
            let anisetteURL = AutoSignConfig.loadCurrent().anisetteServerURL
            if let (p12Data, pass, _) = try? await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(password: GnoixContainerManager.getOrCreateRandomJITLessPassword(), anisetteServerURL: anisetteURL) {
                if ZSignBridge.verifyP12Data(p12Data, password: pass) {
                    let (eTeam, eName, eSHA1) = Self.getP12CertificateInfo(p12Data: p12Data, password: pass)
                    if (hostTeamId == nil || hostTeamId!.isEmpty || eTeam == hostTeamId) && certMatchesHost(eSHA1) {
                        saveJITLessCertificate(p12Data: p12Data, password: pass)
                        invalidateAllContainerSignatures()
                        if !silent { self.progressValue = 1.0 }
                        return (true, "🎉 成功通过 Apple 开发者会话同步免 JIT 证书 (\(eName ?? "开发证书") - Team: \(eTeam ?? "未知"))！")
                    }
                }
            }
        }

        // 6. 第六优先级：如果存在本地已激活的 SideSigner 会话凭证
        let appleID = currentAppleID
        if !appleID.isEmpty {
            if !silent {
                self.progressText = "正在检查本地开发者会话凭证..."
                self.progressValue = 0.8
            }
            if let (exportedURL, pass) = try? await SigningBackendRegistry.shared.current.exportP12File(appleID: appleID),
               let data = try? Data(contentsOf: exportedURL), data.count >= 500 && data.first == 0x30 {
                if ZSignBridge.verifyP12Data(data, password: pass) {
                    let (eTeam, eName, eSHA1) = Self.getP12CertificateInfo(p12Data: data, password: pass)
                    if (hostTeamId == nil || hostTeamId!.isEmpty || eTeam == hostTeamId) && certMatchesHost(eSHA1) {
                        saveJITLessCertificate(p12Data: data, password: pass)
                        invalidateAllContainerSignatures()
                        if !silent { self.progressValue = 1.0 }
                        return (true, "🎉 成功从本地开发者会话同步免 JIT 证书 (\(eName ?? "开发证书") - Team: \(eTeam ?? "未知"))！")
                    }
                }
            }
        }

        // 7. 若本地确实没有任何匹配证书，给出清晰友好的获取指引
        if !silent { self.progressValue = 1.0 }
        let hostInfo = hostTeamId != nil ? "宿主 Team ID: \(hostTeamId!)" : "宿主 Team ID 未知"
        return (false, "本地未检测到匹配当前宿主的免 JIT 开发者证书 (\(hostInfo))。\n\n💡 推荐获取方式：\n1. 在【自签】页面登录 Apple ID，系统将自动生成并同源对齐证书；\n2. 或点击【导入 P12 证书】选取您的开发证书文件 (.p12)。")
    }

    nonisolated private static let jitLessCertPasswordKeychainKey = "gnoix_jitless_cert_password"

    /// 免 JIT 证书 P12 本体的 Keychain 镜像键（证书专题第 4 步）：存 P12 的 Base64 字符串。
    /// SecureStore 只提供 String 存取、代码层无条目大小上限（底层为 kSecClassGenericPassword），
    /// P12 本体通常数 KB、Base64 后约 +33%，可整存。密码不另存镜像——密码已有 Keychain 主副本
    /// （jitLessCertPasswordKeychainKey），按 loadJITLessCertificatePassword 的既有口径即可解镜像。
    nonisolated private static let jitLessCertP12MirrorKeychainKey = "gnoix_jitless_cert_p12_mirror"

    /// 优先从 Keychain (SecureStore) 读取免 JIT 证书密码；若仅存于旧版 UserDefaults 则迁移入 Keychain 并清理 UD 明文键。
    nonisolated public static func loadJITLessCertificatePassword() -> String {
        if let kcPass = SecureStore.value(for: jitLessCertPasswordKeychainKey), !kcPass.isEmpty {
            return kcPass
        }
        if let legacyPass = UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword), !legacyPass.isEmpty {
            if SecureStore.setVerified(legacyPass, for: jitLessCertPasswordKeychainKey) {
                UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePassword)
            }
            return legacyPass
        }
        return ""
    }

    /// 生成或复用本机专属的随机高熵免 JIT P12 密码（持久化于 Keychain，替代硬编码 "password"/"123456"）。
    /// 对存量硬编码密码证书：仅在此迁移/重签路径尝试用已知旧密码验证并重加密为随机高熵密码；
    /// 重加密失败则保留旧密码可读兼容，绝不破坏现有证书。
    nonisolated public static func getOrCreateRandomJITLessPassword() -> String {
        let existing = loadJITLessCertificatePassword()
        let legacyKnownPasswords: Set<String> = ["password", "123456", ""]
        if !existing.isEmpty && !legacyKnownPasswords.contains(existing) {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let generated: String
        if status == errSecSuccess {
            generated = bytes.map { String(format: "%02x", $0) }.joined()
        } else {
            generated = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        }
        // 若已有 UD 证书且密码为存量硬编码值（含空密码），尝试重加密迁移
        if let udData = UserDefaults.standard.data(forKey: UDKey.Container.certificateData),
           udData.count >= 500, udData.first == 0x30 {
            let udPass = UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword) ?? ""
            // 注意：不要过滤空字符串，空密码也是合法的存量证书密码
            let tryPasses = Array(Set([existing, udPass, "password", "123456", ""]))
            for oldPass in tryPasses where ZSignBridge.verifyP12Data(udData, password: oldPass) {
                if let repacked = try? ZSignBridge.repackP12Data(udData, oldPassword: oldPass, newPassword: generated) {
                    UserDefaults.standard.set(repacked, forKey: UDKey.Container.certificateData)
                    if SecureStore.setVerified(generated, for: jitLessCertPasswordKeychainKey) {
                        UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePassword)
                    } else {
                        NSLog("[GnoixContainer] ⚠️ Keychain 写入随机免 JIT 密码失败，临时回退保留 UD 密码键")
                        UserDefaults.standard.set(generated, forKey: UDKey.Container.certificatePassword)
                    }
                    updateJITLessCertificateKeychainMirror(p12Data: repacked)
                    UserDefaults.standard.synchronize()
                    NSLog("[GnoixContainer] ✅ 存量硬编码/空密码免 JIT 证书已重加密为随机高熵密码")
                    return generated
                }
                NSLog("[GnoixContainer] ⚠️ 存量硬编码/空密码证书重加密失败，保留旧密码兼容读取")
                return oldPass
            }
            // 有证书但无法用已知旧密码解出：绝不能写入与 UD 证书不匹配的新密码，保留原密码槽
            NSLog("[GnoixContainer] ⚠️ 现有 UD 证书无法用已知旧密码解析，保留原密码槽不生成新密码")
            return existing
        }
        SecureStore.set(generated, for: jitLessCertPasswordKeychainKey)
        return generated
    }

    nonisolated private static let prevCertificateVaultPurpose = "jitless.cert.prev.p12"
    nonisolated private static let prevCertificatePasswordKeychainKey = "gnoix_jitless_cert_password_prev"

    /// 第 3 批 hotd0g：清理旧版 Documents/cert.p12、pass.txt、custom.mobileprovision 明文双文件轨。
    nonisolated public static func cleanupLegacyCertificateFiles() {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        for name in ["cert.p12", "pass.txt", "custom.mobileprovision"] {
            let url = docs.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
                NSLog("[GnoixContainer] 🧹 已清理旧版明文文件 Documents/%@", name)
            }
        }
    }

    /// 第 2 批 hotd0g：.prev 备份槽迁入 Vault（加密），密码存 Keychain 私有组；旧 UD 明文字段迁移后删除。
    nonisolated public static func migratePreviousCertificateIfNeeded() {
        let ud = UserDefaults.standard
        let legacyP12 = ud.data(forKey: UDKey.Container.certificateDataPrev)
        let legacyPass = ud.string(forKey: UDKey.Container.certificatePasswordPrev) ?? ""
        if GnoixVault.shared.exists(purpose: prevCertificateVaultPurpose) {
            if ud.object(forKey: UDKey.Container.certificateDataPrev) != nil {
                ud.removeObject(forKey: UDKey.Container.certificateDataPrev)
            }
            if ud.object(forKey: UDKey.Container.certificatePasswordPrev) != nil {
                ud.removeObject(forKey: UDKey.Container.certificatePasswordPrev)
            }
            return
        }
        guard let p12 = legacyP12, p12.count >= 500, p12.first == 0x30 else { return }
        do {
            try GnoixVault.shared.store(purpose: prevCertificateVaultPurpose, data: p12)
            if GnoixVault.shared.read(purpose: prevCertificateVaultPurpose) == p12 {
                if !legacyPass.isEmpty {
                    SecureStore.set(legacyPass, for: prevCertificatePasswordKeychainKey)
                }
                ud.removeObject(forKey: UDKey.Container.certificateDataPrev)
                ud.removeObject(forKey: UDKey.Container.certificatePasswordPrev)
                NSLog("[GnoixContainer] ✅ 已将 .prev 证书备份槽加密迁入 Vault 并删除 UD 明文")
            }
        } catch {
            NSLog("[GnoixContainer] ⚠️ .prev 备份槽迁移 Vault 失败，保留旧数据等待重试: %@", error.localizedDescription)
        }
    }

    /// 读取 .prev 备份槽（Vault 密文轨；commit 后不再回退读取 UD 明文）。
    nonisolated public static func loadPreviousCertificate() -> (p12Data: Data, password: String)? {
        migratePreviousCertificateIfNeeded()
        if GnoixVault.shared.exists(purpose: prevCertificateVaultPurpose) {
            guard let data = GnoixVault.shared.read(purpose: prevCertificateVaultPurpose),
                  data.count >= 500, data.first == 0x30 else { return nil }
            let pass = SecureStore.value(for: prevCertificatePasswordKeychainKey) ?? ""
            return (data, pass)
        }
        // 尚未迁移成功（如设备锁定）时保留旧 UD 回退，仅用于避免丢失凭据
        if let legacy = UserDefaults.standard.data(forKey: UDKey.Container.certificateDataPrev),
           legacy.count >= 500, legacy.first == 0x30 {
            let pass = UserDefaults.standard.string(forKey: UDKey.Container.certificatePasswordPrev) ?? ""
            return (legacy, pass)
        }
        return nil
    }

    nonisolated public static func clearPreviousCertificateSlot() {
        GnoixVault.shared.remove(purpose: prevCertificateVaultPurpose)
        SecureStore.removeValue(for: prevCertificatePasswordKeychainKey)
        UserDefaults.standard.removeObject(forKey: UDKey.Container.certificateDataPrev)
        UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePasswordPrev)
    }

    /// 移除本地独立证书时按 SHA1 精确清理四层证书副本（UD/Documents/.prev/Keychain 镜像），不误删 Apple ID 证书。
    public func removeCertificateCopiesMatchingCustomCertificate(sha1: String?, teamID: String?, passwordUsed: String) {
        let targetSHA1 = sha1?.lowercased() ?? ""
        let mainData = UserDefaults.standard.data(forKey: UDKey.Container.certificateData)
        let storedPass = Self.loadJITLessCertificatePassword()
        let udPass = UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword) ?? ""
        let passCandidates = Array(Set([passwordUsed, storedPass, udPass].filter { !$0.isEmpty }))

        var matchedMain = false
        if let data = mainData, data.count >= 500, data.first == 0x30, !targetSHA1.isEmpty {
            for pass in passCandidates {
                if let mainSHA1 = Self.getP12CertificateInfo(p12Data: data, password: pass).certSHA1?.lowercased() {
                    if mainSHA1 == targetSHA1 {
                        matchedMain = true
                        break
                    }
                    break
                }
            }
        }
        if matchedMain {
            Self.backupCurrentCertificateToPrevSlot()
            UserDefaults.standard.removeObject(forKey: UDKey.Container.certificateData)
            UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePassword)
            SecureStore.removeValue(for: Self.jitLessCertPasswordKeychainKey)
            SecureStore.removeValue(for: Self.jitLessCertP12MirrorKeychainKey)
            UserDefaults.standard.synchronize()
            NSLog("[GnoixContainer] 🧹 已按 SHA1 清理与 CustomCert 匹配的免 JIT 证书四层副本")
        } else if !targetSHA1.isEmpty {
            // 检查 Keychain 镜像是否匹配
            if let b64 = SecureStore.value(for: Self.jitLessCertP12MirrorKeychainKey),
               let mirrorData = Data(base64Encoded: b64),
               let mirrorSHA1 = Self.getP12CertificateInfo(p12Data: mirrorData, password: storedPass.isEmpty ? udPass : storedPass).certSHA1?.lowercased(),
               mirrorSHA1 == targetSHA1 {
                SecureStore.removeValue(for: Self.jitLessCertP12MirrorKeychainKey)
                SecureStore.removeValue(for: Self.jitLessCertPasswordKeychainKey)
                NSLog("[GnoixContainer] 🧹 已清理与 CustomCert 匹配的 Keychain 镜像副本")
            }
        }
        // .prev 槽若匹配 CustomCert 也一并清理
        if let prev = Self.loadPreviousCertificate(), prev.p12Data.count >= 500 {
            let prevPasses = Array(Set(([prev.password, passwordUsed, storedPass, udPass, ""]).filter { !$0.isEmpty }))
            for pass in prevPasses {
                if let prevSHA1 = Self.getP12CertificateInfo(p12Data: prev.p12Data, password: pass).certSHA1?.lowercased() {
                    if !targetSHA1.isEmpty && prevSHA1 == targetSHA1 {
                        Self.clearPreviousCertificateSlot()
                        NSLog("[GnoixContainer] 🧹 已清理与 CustomCert 匹配的 Vault .prev 备份槽")
                    }
                    break
                }
            }
        }
        Self.cleanupLegacyCertificateFiles()
        Self.invalidateDiagnosisCache()
    }

    /// 删证 / 覆写主存储前的安全网（证书专题第 2 步）：把当前主存储的免 JIT 证书与密码原样转存到 .prev 备份槽。
    /// 纪律：.prev 只进不出——任何路径都不得主动删除它；新证落盘成功后也不清理，
    /// 它会在下一次备份时被自然覆盖，永远保留「上一张证书」的最后一份本地副本，
    /// 供云端预检（precheckCloudCertificateReuse）在主存储丢失 / 被覆写时按 SHA1 找回复用。
    /// 主存储为空或数据不合法时什么都不做，绝不拿空值覆盖已有的 .prev。
    nonisolated public static func backupCurrentCertificateToPrevSlot() {
        guard let data = UserDefaults.standard.data(forKey: UDKey.Container.certificateData),
              data.count >= 500 && data.first == 0x30 else { return }
        let kcPass = loadJITLessCertificatePassword()
        let pass = kcPass.isEmpty ? (UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword) ?? "") : kcPass
        do {
            try GnoixVault.shared.store(purpose: prevCertificateVaultPurpose, data: data)
            if !pass.isEmpty {
                SecureStore.set(pass, for: prevCertificatePasswordKeychainKey)
            }
            // commit 后清理旧 UD 明文 .prev 字段
            UserDefaults.standard.removeObject(forKey: UDKey.Container.certificateDataPrev)
            UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePasswordPrev)
            NSLog("[GnoixContainer] 💾 已将当前免 JIT 证书加密转存到 Vault .prev 备份槽 (字节数: %ld)", data.count)
        } catch {
            NSLog("[GnoixContainer] ⚠️ .prev 备份槽写入 Vault 失败: %@", error.localizedDescription)
        }
    }

    /// 将当前免 JIT 证书密码同步写入 Keychain 私有组；成功后立即清理 UserDefaults 中的明文密码残留。
    @discardableResult
    nonisolated public static func syncJITLessCertificatePasswordToKeychain(_ password: String) -> Bool {
        if password.isEmpty {
            SecureStore.removeValue(for: jitLessCertPasswordKeychainKey)
            UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePassword)
            return true
        }
        let ok = SecureStore.setVerified(password, for: jitLessCertPasswordKeychainKey)
        if ok {
            UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePassword)
        } else {
            NSLog("[GnoixContainer] ⚠️ 免 JIT 证书密码写入 Keychain 失败，暂保留旧键防丢凭据")
        }
        return ok
    }

    /// 把 P12 本体镜像写入 Keychain（证书专题第 4 步：主存储的跨域副本）。
    /// 定位是【多副本自愈】而非迁移：UserDefaults 主存储仍是内核 / LiveContainer 直读的权威副本
    /// （UD 双写本身是为免疫重签后 Keychain 断层而刻意保留的），Keychain 只存一份镜像，
    /// 供 UD 被清（重装 / 清缓存 / 系统回收）时由 ensureMainCertificateStoreHealed 恢复。
    /// 纪律：镜像写一律静默失败——SecureStore.set 不抛错、失败仅其内部打日志，绝不影响调用方主流程。
    /// 与 .prev 的分工：.prev 是同一 UD 域内「上一张证」的备份；本镜像是另一存储域内「当前证」的副本，两者互不替代。
    nonisolated public static func updateJITLessCertificateKeychainMirror(p12Data: Data) {
        guard p12Data.count >= 500 && p12Data.first == 0x30 else { return }
        SecureStore.set(p12Data.base64EncodedString(), for: jitLessCertP12MirrorKeychainKey)
    }

    /// 读取 Keychain 镜像并校验合法性（密码按 loadJITLessCertificatePassword 的既有口径取），合法返回 (数据, SHA1)，否则 nil。
    nonisolated private static func validKeychainMirrorCertificate() -> (p12Data: Data, sha1: String)? {
        guard let b64 = SecureStore.value(for: jitLessCertP12MirrorKeychainKey), !b64.isEmpty,
              let data = Data(base64Encoded: b64),
              data.count >= 500 && data.first == 0x30 else { return nil }
        let pass = loadJITLessCertificatePassword()
        guard let sha1 = getP12CertificateInfo(p12Data: data, password: pass).certSHA1, !sha1.isEmpty else { return nil }
        return (data, sha1.lowercased())
    }

    /// 主存储自愈（证书专题第 4 步）：只在读取主存储的入口处调用，判定方向写死——UD 永远权威，镜像只是恢复源。
    /// 1. UD 合法（≥500B、0x30 头且能解出 SHA1）→ 以 UD 为准；镜像缺失或 SHA1 与 UD 不一致时才刷新镜像，结束。
    /// 2. UD 缺失 / 不合法但镜像合法 → 先走 .prev 安全网备份，再用镜像恢复 UD 主存储
    ///    （密码键按 loadJITLessCertificatePassword 口径补写），记 ♻️ 自愈日志。
    /// 3. 两者皆无 → 什么都不做，交给后续云端预检 / 新申请流程接管。
    /// 全程无网络请求；健康路径开销仅两次 P12 解析（UD 与镜像各一）。
    nonisolated public static func ensureMainCertificateStoreHealed() {
        let kcPassword = loadJITLessCertificatePassword()
        if let udData = UserDefaults.standard.data(forKey: UDKey.Container.certificateData),
           udData.count >= 500 && udData.first == 0x30 {
            // UD 权威：优先用 Keychain 密码验证，若失步则兜底尝试 UD 密码（含空密码）
            var candidatePasswords: [String] = [kcPassword]
            if let udPass = UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword),
               !candidatePasswords.contains(udPass) {
                candidatePasswords.append(udPass)
            }
            if !candidatePasswords.contains("") {
                candidatePasswords.append("")
            }
            for pass in candidatePasswords {
                if let udSHA1 = getP12CertificateInfo(p12Data: udData, password: pass).certSHA1, !udSHA1.isEmpty {
                    if pass != kcPassword {
                        syncJITLessCertificatePasswordToKeychain(pass)
                    }
                    // 第 3 批 hotd0g：自愈同步进 Keychain 镜像前先校验 UD 证书 SHA1 与宿主 profile 一致，不一致不固化
                    let hostSHA1s = Set(getHostProvisioningProfileInfo().certSHA1s.map {
                        $0.uppercased().replacingOccurrences(of: ":", with: "")
                    })
                    let normalizedUD = udSHA1.uppercased().replacingOccurrences(of: ":", with: "")
                    if !hostSHA1s.isEmpty && !hostSHA1s.contains(normalizedUD) {
                        // 刚在 7460 决策页显式导入的同账号共享备份证书：保留该证书供本次签名使用，不立刻按旧宿主描述文件回滚
                        let importedAt = UserDefaults.standard.double(forKey: "gnoix_cloud_backup_cert_imported_at")
                        let isRecentSharedBackupImport = importedAt > 0 && (Date().timeIntervalSince1970 - importedAt) < 900
                        if isRecentSharedBackupImport {
                            if validKeychainMirrorCertificate()?.sha1 != udSHA1.lowercased() {
                                updateJITLessCertificateKeychainMirror(p12Data: udData)
                            }
                            NSLog("[GnoixContainer] ℹ️ 检测到刚导入的同账号共享备份证书，保留主存储 (SHA1: %@) 供本次签名使用", normalizedUD)
                            return
                        }
                        // ID 签名宿主下若 UD 被独立 P12 误覆盖，尝试从 .prev 备份槽或 Keychain 镜像无感恢复匹配宿主的 Apple ID 证书
                        if !SigningEngine.shared.isHostDistributionSigned,
                           let restored = findMatchingHostCertificate(inHostSHA1s: hostSHA1s, fallbackPasswords: candidatePasswords) {
                            backupCurrentCertificateToPrevSlot()
                            UserDefaults.standard.set(restored.p12Data, forKey: UDKey.Container.certificateData)
                            syncJITLessCertificatePasswordToKeychain(restored.password)
                            updateJITLessCertificateKeychainMirror(p12Data: restored.p12Data)
                            UserDefaults.standard.synchronize()
                            invalidateDiagnosisCache()
                            NSLog("[GnoixContainer] ♻️ 检测到 ID 签宿主沙盒证书被误覆盖 (%@)，已自动从%@无感恢复宿主匹配证书 (%@)", normalizedUD, restored.source, restored.sha1)
                            return
                        }
                        NSLog("[GnoixContainer] ⚠️ 自愈校验：UD 证书 SHA1 (%@) 与宿主 profile 不一致，跳过 Keychain 镜像固化", normalizedUD)
                        return
                    }
                    // 仅在镜像缺失 / 已过期（与 UD 不是同一张证）时刷新镜像
                    if validKeychainMirrorCertificate()?.sha1 != udSHA1.lowercased() {
                        updateJITLessCertificateKeychainMirror(p12Data: udData)
                    }
                    return
                }
            }
        }
        guard let mirror = validKeychainMirrorCertificate() else { return }
        let hostSHA1s = Set(getHostProvisioningProfileInfo().certSHA1s.map {
            $0.uppercased().replacingOccurrences(of: ":", with: "")
        })
        let normalizedMirror = mirror.sha1.uppercased().replacingOccurrences(of: ":", with: "")
        if !hostSHA1s.isEmpty && !hostSHA1s.contains(normalizedMirror) {
            NSLog("[GnoixContainer] ⚠️ 自愈校验：Keychain 镜像 SHA1 (%@) 与宿主 profile 不一致，拒绝固化回 UD", normalizedMirror)
            return
        }
        backupCurrentCertificateToPrevSlot()
        UserDefaults.standard.set(mirror.p12Data, forKey: UDKey.Container.certificateData)
        // 清理历史明文密码键，密码仅留在 Keychain 私有组
        if !kcPassword.isEmpty {
            UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePassword)
        }
        UserDefaults.standard.synchronize()
        NSLog("[GnoixContainer] ♻️ 主存储免 JIT 证书缺失/损坏，已从 Keychain 镜像自愈恢复 (SHA1: %@，字节数: %ld)", mirror.sha1, mirror.p12Data.count)
    }

    /// 在 .prev 备份槽与 Keychain 镜像中查找与当前宿主描述文件 SHA1 一致的 P12 证书，供 ID 签宿主被误覆写时自动恢复。
    nonisolated private static func findMatchingHostCertificate(
        inHostSHA1s hostSHA1s: Set<String>,
        fallbackPasswords: [String]
    ) -> (p12Data: Data, password: String, sha1: String, source: String)? {
        if let prev = loadPreviousCertificate(), prev.p12Data.count >= 500 && prev.p12Data.first == 0x30 {
            let passes = Array(Set(([prev.password] + fallbackPasswords).filter { !$0.isEmpty })) + [""]
            for pass in passes {
                if let sha1 = getP12CertificateInfo(p12Data: prev.p12Data, password: pass).certSHA1 {
                    let normalized = sha1.uppercased().replacingOccurrences(of: ":", with: "")
                    if hostSHA1s.contains(normalized) {
                        return (prev.p12Data, pass, normalized, ".prev 备份槽")
                    }
                }
            }
        }
        if let b64 = SecureStore.value(for: jitLessCertP12MirrorKeychainKey),
           let mirrorData = Data(base64Encoded: b64),
           mirrorData.count >= 500 && mirrorData.first == 0x30 {
            let passes = Array(Set(fallbackPasswords.filter { !$0.isEmpty })) + [""]
            for pass in passes {
                if let sha1 = getP12CertificateInfo(p12Data: mirrorData, password: pass).certSHA1 {
                    let normalized = sha1.uppercased().replacingOccurrences(of: ":", with: "")
                    if hostSHA1s.contains(normalized) {
                        return (mirrorData, pass, normalized, "Keychain 镜像")
                    }
                }
            }
        }
        return nil
    }

    public func saveJITLessCertificate(p12Data: Data, password: String) {
        guard p12Data.count >= 500 && p12Data.first == 0x30 else {
            NSLog("[GnoixContainer] ⚠️ 传入的证书数据不是合法的 PKCS#12 二进制，忽略写入")
            return
        }
        // 覆写主存储前先把旧证书转存备份槽（安全网纪律见 backupCurrentCertificateToPrevSlot）
        Self.backupCurrentCertificateToPrevSlot()

        var effectiveData = p12Data
        // 自动兼容现代 OpenSSL 3 (AES-256-CBC) 格式
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: password]
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        if status == -26275 /* errSecDecode */ {
            if let legacyData = try? ZSignBridge.convertToLegacyP12Data(p12Data, password: password) {
                effectiveData = legacyData
            }
        }

        // 密码主存储写入 Keychain (SecureStore)；成功后立即清除 UserDefaults 中的明文密码键。
        // 仅在极端 Keychain 全部候选组不可用时打告警并临时回退写入，避免直接丢证书。
        UserDefaults.standard.set(effectiveData, forKey: UDKey.Container.certificateData)
        if Self.syncJITLessCertificatePasswordToKeychain(password) {
            UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePassword)
        } else if !password.isEmpty {
            UserDefaults.standard.set(password, forKey: UDKey.Container.certificatePassword)
        }
        // 证书专题第 4 步：把同一份 P12 镜像写入 Keychain，作为 UD 主存储的跨域副本（静默失败，绝不影响主流程）
        Self.updateJITLessCertificateKeychainMirror(p12Data: effectiveData)

        // 深度提取 Team ID 并持久化，供全系统严格比对
        let (extractedTeam, _, _) = Self.getP12CertificateInfo(p12Data: effectiveData, password: password)
        if let team = extractedTeam, !team.isEmpty {
            UserDefaults.standard.set(team, forKey: UDKey.Container.certificateTeamID)
        }

        // 第 3 批 hotd0g：停写 Documents/pass.txt 与 Documents/cert.p12 明文双文件轨，并清理存量文件
        Self.cleanupLegacyCertificateFiles()

        UserDefaults.standard.synchronize()
        Self.invalidateDiagnosisCache()

        // 如实报告：证书与宿主描述文件同源才算"就绪"，
        // 否则只是把它存下来了，免 JIT 仍然跑不起来（旧实现这里无条件打"全面就绪"，误导排查）
        let (_, _, savedSHA1) = Self.getP12CertificateInfo(p12Data: effectiveData, password: password)
        let (_, _, hostSHA1s) = Self.getHostProvisioningProfileInfo()
        let normalizedSaved = (savedSHA1 ?? "").uppercased().replacingOccurrences(of: ":", with: "")
        let hostSet = Set(hostSHA1s.map { $0.uppercased().replacingOccurrences(of: ":", with: "") })
        let matched = hostSet.isEmpty || hostSet.contains(normalizedSaved)
        if matched {
            NSLog("[GnoixContainer] 🎉 成功同步 JITLess 个人证书与密码 (字节数: %ld, Team ID: %@, SHA1: %@)，与宿主同源，免 JIT 模式就绪！", effectiveData.count, extractedTeam ?? "未知", normalizedSaved)
        } else {
            NSLog("[GnoixContainer] ⚠️ 已保存免 JIT 证书 (Team: %@, SHA1: %@)，但与宿主描述文件证书不同源 (宿主: %@)，免 JIT 仍不可用", extractedTeam ?? "未知", normalizedSaved, hostSet.joined(separator: ","))
        }
        self.objectWillChange.send()
    }

    public func importP12Certificate(url: URL, password: String, asSharedCloudBackup: Bool = false) -> (success: Bool, message: String) {
        guard let p12Data = try? Data(contentsOf: url), p12Data.count >= 500 && p12Data.first == 0x30 else {
            return (false, "无效的 P12 证书文件，请确保文件格式正确且未损坏")
        }
        guard ZSignBridge.verifyP12Data(p12Data, password: password) else {
            return (false, "❌ 证书密码错误或私钥无法解密！请检查您输入的证书密码后重试。")
        }
        saveJITLessCertificate(p12Data: p12Data, password: password)
        if asSharedCloudBackup {
            // 参考 BariStore：同账号多设备共享证书期间，暂不按旧宿主描述文件回滚刚导入的备份证书
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "gnoix_cloud_backup_cert_imported_at")
            UserDefaults.standard.synchronize()
        }
        invalidateAllContainerSignatures()
        return (true, "🎉 成功导入免 JIT P12 证书！已重置所有容器应用的旧签名。")
    }

    /// 清除所有已安装容器应用的旧签名标签缓存，仅在证书实质性变更时才按需调用
    public func invalidateAllContainerSignatures(force: Bool = false) {
        Self.invalidateDiagnosisCache()
        if force {
            let fm = FileManager.default
            guard let apps = try? fm.contentsOfDirectory(at: applicationsDirectory, includingPropertiesForKeys: nil) else { return }
            for appURL in apps {
                let tag = appURL.appendingPathComponent(".gnoix_signed_tag")
                try? fm.removeItem(at: tag)
                let sliceCache = appURL.appendingPathComponent(".gnoix_slice_sign_cache.plist")
                try? fm.removeItem(at: sliceCache)
            }
            NSLog("[GnoixContainer] 🧹 已清空所有容器应用的旧签名标签缓存")
        }
    }

    nonisolated private static func existingKeychainGroupIDs(
        in baseDirectory: URL,
        excludingUUID: String,
        fileManager fm: FileManager
    ) -> Set<Int> {
        var used = Set<Int>()
        guard let entries = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return used
        }
        for dir in entries {
            if dir.lastPathComponent == excludingUUID { continue }
            let infoURL = dir.appendingPathComponent("LCContainerInfo.plist")
            guard let data = try? Data(contentsOf: infoURL),
                  let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else { continue }
            if let number = dict["keychainGroupId"] as? NSNumber {
                let value = number.intValue
                if value >= 0 && value < 128 {
                    used.insert(value)
                }
            } else if dict["bundleId"] != nil || dict["appIdentifier"] != nil {
                // 旧版 Gnoix 容器缺少 keychainGroupId，此前实际隐式落在组 0；新容器分配时需避开组 0。
                used.insert(0)
            }
        }
        return used
    }

    nonisolated private static func allocateKeychainGroupID(preferZero: Bool, used: Set<Int>) -> Int {
        if preferZero && !used.contains(0) { return 0 }
        let free = (0..<128).filter { !used.contains($0) }
        if let pick = free.randomElement() { return pick }
        return 0
    }

    /// 读取客态可执行文件原始构建 SDK 版本，并按官方 LC 规则生成 spoofSDKVersion 值。
    nonisolated static func autoGuestSpoofSDKValue(forExecutablePath path: String) -> UInt32 {
        guard !path.isEmpty else { return 0 }
        let sdk = LCMachOHelper.guestSDKVersion(forExecutable: path)
        guard sdk > 0 else { return 0 }
        return max(sdk, UInt32(0x000b0000))
    }

    /// 统一保留或初始化单应用兼容设置，防止扫描补签/覆盖升级/重签把用户已修改的开关洗回默认值。
    nonisolated static func preserveOrDefaultCompatFlags(
        in lcDict: inout [String: Any],
        executablePath: String?
    ) {
        let userCustomCompat = (lcDict["GnoixUserCustomCompat"] as? Bool) == true
        let userExplicitHideLC = (lcDict["GnoixUserExplicitHideLC"] as? Bool) == true
        let userSafeMode = (lcDict["GnoixUserSafeMode"] as? Bool) == true

        if userCustomCompat {
            if lcDict["doUseLCBundleId"] == nil {
                lcDict["doUseLCBundleId"] = false
            }
        } else {
            lcDict["doUseLCBundleId"] = false
        }

        if userExplicitHideLC || userCustomCompat {
            if lcDict["hideLiveContainer"] == nil {
                lcDict["hideLiveContainer"] = false
            }
        } else {
            lcDict["hideLiveContainer"] = false
        }

        // 兼容旧版误写键名 bypassAssertMainThread -> bypassAssertBarrierOnQueue
        if lcDict["bypassAssertBarrierOnQueue"] == nil,
           let legacyBypass = lcDict["bypassAssertMainThread"] as? Bool {
            lcDict["bypassAssertBarrierOnQueue"] = legacyBypass
            lcDict.removeValue(forKey: "bypassAssertMainThread")
        }

        // 对齐官方 LC：免静态 Mach-O 注入架构下，dontInjectTweakLoader 默认设为 true（启动前会按插件状态刷新）
        if lcDict["dontInjectTweakLoader"] == nil {
            lcDict["dontInjectTweakLoader"] = true
        }
        lcDict["dontLoadTweakLoader"] = userSafeMode

        for pickerKey in ["fixFilePicker", "fixFilePickerNew", "doSymlinkInbox"] where lcDict[pickerKey] == nil {
            lcDict[pickerKey] = false
        }

        if !userCustomCompat, let executablePath, !executablePath.isEmpty {
            _ = applyAutoSpoofSDKVersionIfNeeded(to: &lcDict, executablePath: executablePath)
        }
    }

    /// 对齐官方 LiveContainer：未手动修改兼容选项且尚未设置 spoofSDKVersion 的客态，
    /// 使用自身主二进制原始 SDK 版本伪装；已有值一律保留，避免升级迁移给原本正常的应用引入回归。
    @discardableResult
    nonisolated static func applyAutoSpoofSDKVersionIfNeeded(
        to lcInfo: inout [String: Any],
        executablePath: String
    ) -> Bool {
        guard !executablePath.isEmpty else { return false }
        if (lcInfo["GnoixUserCustomCompat"] as? Bool) == true { return false }
        let current = (lcInfo["spoofSDKVersion"] as? NSNumber)?.uint32Value ?? 0
        guard current == 0 else { return false }
        let autoSdk = autoGuestSpoofSDKValue(forExecutablePath: executablePath)
        guard autoSdk > 0 else { return false }
        lcInfo["spoofSDKVersion"] = NSNumber(value: autoSdk)
        return true
    }

    nonisolated public static func createContainerDataDirectory(uuid: String, bundleId: String, baseDirectory: URL, fileManager: FileManager = .default) throws -> URL {
        guard UUID(uuidString: uuid) != nil else {
            throw NSError(domain: "GnoixContainer", code: 1, userInfo: [NSLocalizedDescriptionKey: "容器数据 UUID 无效"])
        }

        let appDataDir = baseDirectory.appendingPathComponent(uuid, isDirectory: true)
        let containerInfoURL = appDataDir.appendingPathComponent("LCContainerInfo.plist")
        let existedBefore = fileManager.fileExists(atPath: appDataDir.path)
        let containerInfoExisted = fileManager.fileExists(atPath: containerInfoURL.path)
        var originalInfo: [String: Any] = [:]
        if containerInfoExisted,
           let data = try? Data(contentsOf: containerInfoURL),
           let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
            originalInfo = dict
        }

        let directories = [
            "Documents",
            "Documents/Inbox",
            "Library/Preferences",
            "Library/Caches",
            "Library/Application Support",
            "Library/Cookies",
            "Library/WebKit",
            "SystemData",
            "tmp"
        ]
        for relativePath in directories {
            let directoryURL = appDataDir.appendingPathComponent(relativePath, isDirectory: true)
            var statBuf = stat()
            if lstat(directoryURL.path, &statBuf) == 0 {
                if (statBuf.st_mode & S_IFMT) == S_IFDIR {
                    continue
                } else {
                    try? fileManager.removeItem(at: directoryURL)
                }
            }
            do {
                try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            } catch {
                throw NSError(domain: "GnoixContainer", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "无法创建容器目录 \(directoryURL.path)：\(error.localizedDescription)",
                    NSUnderlyingErrorKey: error,
                    "conflictingPath": directoryURL.path
                ])
            }
        }

        // 对齐官方 LiveContainer 的 LCContainerInfo.plist 结构：
        // appIdentifier / name / keychainGroupId / isolateAppGroup / spoofIdentifierForVendor。
        // 其中 keychainGroupId 决定客态 SecItem hook 使用的隔离 Keychain 组（0...127），
        // 必须每个数据容器唯一，否则多个微信/不同应用会共享同一 Keychain 命名空间。
        var info = originalInfo
        let usedGroups = existingKeychainGroupIDs(in: baseDirectory, excludingUUID: uuid, fileManager: fileManager)
        var preservedGroup: Int? = nil
        if let number = info["keychainGroupId"] as? NSNumber {
            let value = number.intValue
            if value >= 0 && value < 128 {
                // 已有容器永远保留自己的 Keychain 组，避免升级后登录态/加密密钥丢失。
                preservedGroup = value
            }
        }
        if let group = preservedGroup {
            info["keychainGroupId"] = NSNumber(value: group)
        } else if existedBefore || containerInfoExisted {
            // 旧版 Gnoix 容器没有 keychainGroupId，此前实际隐式落在组 0；沿用组 0 保证已有登录态不丢。
            info["keychainGroupId"] = NSNumber(value: 0)
        } else {
            // 新容器随机分配空闲组，避免与已有容器/已删除容器历史 Keychain 数据串用。
            let allocated = allocateKeychainGroupID(preferZero: false, used: usedGroups)
            info["keychainGroupId"] = NSNumber(value: allocated)
        }

        let currentAppId = (info["appIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if currentAppId.isEmpty {
            info["appIdentifier"] = bundleId
        }
        let currentName = (info["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if currentName.isEmpty {
            let fallback = (info["profileName"] as? String)
                ?? (info["appName"] as? String)
                ?? bundleId
            info["name"] = fallback.isEmpty ? bundleId : fallback
        }
        // 新容器默认隔离 App Group + 伪装 IDFV：否则多开实例共享 App Group 容器与 identifierForVendor，容易串号。
        // 存量容器保留原值、不静默迁移，避免切过去后旧共享目录里的登录态丢失。
        let isBrandNewContainer = !existedBefore && !containerInfoExisted
        if info["isolateAppGroup"] == nil { info["isolateAppGroup"] = isBrandNewContainer }
        if info["spoofIdentifierForVendor"] == nil { info["spoofIdentifierForVendor"] = isBrandNewContainer }
        if (info["spoofIdentifierForVendor"] as? Bool) == true,
           ((info["spoofedIdentifierForVendor"] as? String) ?? "").isEmpty {
            info["spoofedIdentifierForVendor"] = UUID().uuidString
        }
        info["bundleId"] = bundleId

        let changed = !containerInfoExisted || !NSDictionary(dictionary: info).isEqual(to: originalInfo)
        if changed {
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            try data.write(to: containerInfoURL, options: .atomic)
        }
        return appDataDir
    }

    /// 收集容器应用关联的全部数据容器 UUID（含当前激活容器与多号数据容器，主容器排最前并去重）
    nonisolated private static func collectDataProfileUUIDs(
        fromAppBundleURL appBundleURL: URL,
        fallbackUUID: String
    ) -> [(uuid: String, name: String)] {
        var result: [(uuid: String, name: String)] = []
        var seen = Set<String>()

        func appendProfile(uuid rawUUID: String?, name rawName: String?) {
            let uuid = (rawUUID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !uuid.isEmpty, seen.insert(uuid).inserted else { return }
            let trimmedName = (rawName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            result.append((uuid: uuid, name: trimmedName.isEmpty ? "默认容器" : trimmedName))
        }

        let lcDict: [String: Any] = GnoixContainerService.shared.readAppInfo(folderName: appBundleURL.lastPathComponent) ?? [:]

        let primaryUUID = (lcDict["LCDataUUID"] as? String)
            ?? (lcDict[UDKey.Container.selectedContainer] as? String)
            ?? fallbackUUID
        let rawGnoixList = lcDict["GnoixDataContainers"] as? [[String: Any]] ?? []
        let primaryGnoixName = rawGnoixList.first(where: { ($0["uuid"] as? String) == primaryUUID })?["name"] as? String
        appendProfile(uuid: primaryUUID, name: primaryGnoixName)

        appendProfile(uuid: lcDict["LCDataUUID"] as? String, name: nil)
        appendProfile(uuid: lcDict[UDKey.Container.selectedContainer] as? String, name: nil)

        for entry in rawGnoixList {
            appendProfile(uuid: entry["uuid"] as? String, name: entry["name"] as? String)
        }
        if let rawLCList = lcDict["LCContainers"] as? [[String: Any]] {
            for entry in rawLCList {
                appendProfile(uuid: entry["folderName"] as? String, name: entry["name"] as? String)
            }
        }
        appendProfile(uuid: fallbackUUID, name: nil)

        return result
    }

    /// 查找指定 Bundle ID 在卸载时选择「保留数据」后遗留的未绑定数据容器目录（主容器优先、按保留时间降序）
    nonisolated private static func findPreservedDataContainers(
        forBundleId bundleId: String,
        inDataDirectory dataDir: URL,
        excludingReferencedAppsIn appsDir: URL,
        fileManager fm: FileManager = .default
    ) -> [(uuid: String, name: String, isPrimary: Bool, preservedAt: TimeInterval)] {
        let targetBundle = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !targetBundle.isEmpty else { return [] }

        var referencedUUIDs = Set<String>()
        if let appBundles = try? fm.contentsOfDirectory(at: appsDir, includingPropertiesForKeys: nil) {
            for bundleURL in appBundles where bundleURL.pathExtension.lowercased() == "app" {
                for profile in collectDataProfileUUIDs(fromAppBundleURL: bundleURL, fallbackUUID: "") {
                    referencedUUIDs.insert(profile.uuid)
                }
            }
        }

        guard let subDirs = try? fm.contentsOfDirectory(
            at: dataDir,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else {
            return []
        }

        var matched: [(uuid: String, name: String, isPrimary: Bool, preservedAt: TimeInterval)] = []
        for dir in subDirs {
            let uuid = dir.lastPathComponent
            guard !referencedUUIDs.contains(uuid) else { continue }
            guard let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory, isDir else { continue }

            let containerInfoURL = dir.appendingPathComponent("LCContainerInfo.plist")
            let containerInfo: [String: Any]? = {
                guard let data = try? Data(contentsOf: containerInfoURL),
                      let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
                    return nil
                }
                return dict
            }()

            var matchedBundle = (containerInfo?["bundleId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if matchedBundle?.isEmpty != false {
                let mcmURL = dir.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
                if let mcmData = try? Data(contentsOf: mcmURL),
                   let mcm = try? PropertyListSerialization.propertyList(from: mcmData, options: [], format: nil) as? [String: Any],
                   let mcmID = mcm["MCMMetadataIdentifier"] as? String {
                    matchedBundle = mcmID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                }
            }

            guard matchedBundle == targetBundle else { continue }

            let profileName = (containerInfo?["profileName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isPrimary = (containerInfo?["isPrimary"] as? Bool) ?? false
            let modTime = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let preservedAt = (containerInfo?["preservedAt"] as? TimeInterval) ?? modTime
            matched.append((
                uuid: uuid,
                name: (profileName?.isEmpty == false) ? profileName! : "默认容器",
                isPrimary: isPrimary,
                preservedAt: preservedAt
            ))
        }

        return matched.sorted { lhs, rhs in
            if lhs.isPrimary != rhs.isPrimary {
                return lhs.isPrimary
            }
            return lhs.preservedAt > rhs.preservedAt
        }
    }

    /// 获取当前容器代码签名使用的最有效描述文件路径 (严格对齐 LiveContainer 官方：第一优先使用宿主当前运行环境的 embedded.mobileprovision)
    public func getEffectiveContainerProvisionPath() -> String {
        let fm = FileManager.default
        let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask).first!

        let hostTeamId = Self.getHostProvisioningProfileInfo().teamId
        let p12TeamId = diagnoseCertificate().p12TeamId
        let targetTeamId = p12TeamId ?? hostTeamId

        // 0. 第 0/2 批 hotd0g：不再读取 Documents/custom.mobileprovision 明文副本；
        // 独立证书描述文件统一从 Vault 读取，经 SigningEngine 临时物化路径提供。
        if let creds = SigningEngine.shared.getActiveCustomSigningCredentials(), fm.fileExists(atPath: creds.provisionPath) {
            let info = SigningEngine.shared.parseMobileProvision(data: (try? Data(contentsOf: URL(fileURLWithPath: creds.provisionPath))) ?? Data())
            if targetTeamId == nil || info.teamID.isEmpty || info.teamID == targetTeamId {
                return creds.provisionPath
            }
        }

        // 1. App Bundle 内置的描述文件 (宿主 App 当前运行所绑定的权威签名描述文件)
        if let embedded = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") {
            return embedded
        }
        let bundleProv = Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision").path
        if fm.fileExists(atPath: bundleProv) {
            return bundleProv
        }

        // 2. 检查输出目录中的 embedded.mobileprovision
        let outputDir = SigningEngine.shared.getOutputIPADirectory()
        let outProv = outputDir.appendingPathComponent("embedded.mobileprovision")
        if fm.fileExists(atPath: outProv.path) {
            return outProv.path
        }

        // 3. 检查最近续签拉取的官方描述文件
        let profilesDir = docsDir.appendingPathComponent("ProvisioningProfiles", isDirectory: true)
        let hostAppName = Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String ?? "Gnoix"
        let candidateProfileNames = ["\(hostAppName)_latest.mobileprovision", "Gnoix_latest.mobileprovision"]
        for pName in candidateProfileNames {
            let candidate = profilesDir.appendingPathComponent(pName)
            if fm.fileExists(atPath: candidate.path) {
                return candidate.path
            }
        }

        return Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision").path
    }

    /// 计算应用当前应匹配的代码签名标签 (绑定宿主 Bundle ID、证书数据摘要与描述文件哈希，防止因证书更换导致签名失效)
    nonisolated public func generateContainerSignatureTag(p12Data: Data?, provisionPath: String) -> String {
        _ = provisionPath
        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        var p12Digest = "none"
        if let p12Data = p12Data, p12Data.count >= 500 {
            p12Digest = Insecure.SHA1.hash(data: p12Data).map { String(format: "%02x", $0) }.prefix(12).joined()
        }
        // iOS 内核校验沙盒二进制签名只认签名证书 (p12) 与宿主 Bundle ID，不认描述文件 CreationDate/UUID；
        // 去掉易变的 provDigest，确保覆盖安装新版 Gnoix 或 7 天续签后所有沙盒应用直接 0 延迟极速启动。
        return "\(hostBundleId)|\(p12Digest)|zsign-v10"
    }

    /// 第 3 批 hotd0g：启动时校验 UD 证书 SHA1 与宿主 profile 一致；不一致只警告日志，不自动删证。
    /// 复用 init 内已解析的 P12/描述文件结果，避免启动阶段重复解密 P12 与解析描述文件造成首帧卡顿。
    nonisolated private static func logHostProfileValidationIfNeeded(p12SHA1: String?, hostCertSHA1s: Set<String>) {
        guard !hostCertSHA1s.isEmpty else { return }
        let hostSet = Set(hostCertSHA1s.map {
            $0.uppercased().replacingOccurrences(of: ":", with: "")
        })
        guard let sha1 = p12SHA1, !sha1.isEmpty else {
            NSLog("[GnoixContainer] ⚠️ 启动校验：UD 免 JIT 证书无法解析出 SHA1，仅警告不自动删除")
            return
        }
        let normalized = sha1.uppercased().replacingOccurrences(of: ":", with: "")
        if !hostSet.contains(normalized) {
            NSLog("[GnoixContainer] ⚠️ 启动校验：UD 免 JIT 证书 SHA1 (%@) 与宿主 profile 不一致，疑似外部植入；按策略仅警告，不自动删除", normalized)
        }
    }

    private init() {
        Self.cleanupLegacyCertificateFiles()
        Self.migratePreviousCertificateIfNeeded()
        if let data = UserDefaults.standard.data(forKey: UDKey.Container.certificateData) {
            let (hostTeamId, _, hostCertSHA1s) = Self.getHostProvisioningProfileInfo()
            var p12Pass = Self.loadJITLessCertificatePassword()
            if p12Pass.isEmpty { p12Pass = UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword) ?? "" }
            let (cachedTeamId, _, cachedSHA1) = Self.getP12CertificateInfo(p12Data: data, password: p12Pass)

            let isStaleTeam = (hostTeamId != nil && cachedTeamId != nil && !hostTeamId!.isEmpty && !cachedTeamId!.isEmpty && hostTeamId != cachedTeamId)
            if isStaleTeam {
                // 第 3 批 hotd0g：仅警告日志，不因 Team 与宿主不一致自动删证
                NSLog("[GnoixContainer] ⚠️ 检测到本地免 JIT 证书 Team (%@) 与宿主 Team (%@) 不一致，按策略保留证书不自动删除", cachedTeamId ?? "未知", hostTeamId ?? "未知")
            }
            let isPasswordInvalid = !ZSignBridge.verifyP12Data(data, password: p12Pass)
            var stillInvalid = isPasswordInvalid
            var finalSHA1 = cachedSHA1
            if isPasswordInvalid, let legacyPass = Self.findValidPassword(for: data, preferredPass: p12Pass) {
                // 存量硬编码密码证书读取兼容：仅在迁移/重签路径使用，成功验证后升级密码槽
                p12Pass = legacyPass
                SecureStore.set(legacyPass, for: Self.jitLessCertPasswordKeychainKey)
                UserDefaults.standard.set(legacyPass, forKey: UDKey.Container.certificatePassword)
                stillInvalid = !ZSignBridge.verifyP12Data(data, password: p12Pass)
                finalSHA1 = Self.getP12CertificateInfo(p12Data: data, password: p12Pass).certSHA1 ?? finalSHA1
            }
            if data.count < 500 || data.first != 0x30 || stillInvalid {
                NSLog("[GnoixContainer] ⚠️ 检测到本地免 JIT 证书数据损坏或无法解密，自动清理坏缓存...")
                Self.backupCurrentCertificateToPrevSlot()
                UserDefaults.standard.removeObject(forKey: UDKey.Container.certificateData)
                UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePassword)
                UserDefaults.standard.synchronize()
            } else {
                Self.logHostProfileValidationIfNeeded(p12SHA1: finalSHA1, hostCertSHA1s: hostCertSHA1s)
                if !SigningEngine.shared.isHostDistributionSigned {
                    Self.ensureMainCertificateStoreHealed()
                }
            }
        }

        // 自动排查并清理此前误写入全局 CustomCerts 的非一年证书残留
        if SigningEngine.shared.hasCustomCertificate() {
            if !SigningEngine.shared.isOneYearCustomCertificate {
                SigningEngine.shared.removeCustomCertificate()
                AutoSignManager.shared.refreshCertInfo()
                NSLog("[GnoixContainer] 🧹 已自动清理误写入 Vault 的证书残留，彻底恢复纯正 Apple ID 签状态")
            }
        }

        // 加载持久化的置顶应用 ID 列表、排序偏好与单应用启动方式
        self.pinnedAppIDs = UserDefaults.standard.stringArray(forKey: Self.pinnedAppsKey) ?? []
        self.customAppOrderIDs = UserDefaults.standard.stringArray(forKey: Self.customAppOrderKey) ?? []
        if let savedSortRaw = UserDefaults.standard.string(forKey: Self.appSortOrderKey),
           let savedSort = ContainerAppSortOrder(rawValue: savedSortRaw) {
            self.sortOrder = savedSort
        }
        self.appLaunchModes = UserDefaults.standard.dictionary(forKey: Self.appLaunchModesKey) as? [String: String] ?? [:]
        self.lastOpenedDates = UserDefaults.standard.dictionary(forKey: Self.lastOpenedDatesKey) as? [String: Double] ?? [:]

        // 首帧优先：先用上次的列表快照渲染，真实扫描（逐个读取 Info.plist / 图标 / 体积）延后到首帧之后。
        restoreCachedInstalledApps()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
            self?.scanInstalledApps()
        }
    }

    // MARK: - 应用列表快照（避免启动时同步扫描阻塞首帧）

    private static let appsCacheKey = "Gnoix_ContainerAppsCache_v1"

    private struct CachedContainerApp: Codable {
        let id: String
        let name: String
        let bundleId: String
        let version: String
        let folderName: String
        let dataUUID: String
        let sizeString: String
        let installedDate: Double
        let dataDirectoryError: String?
        let isJITEnabled: Bool
    }

    private func restoreCachedInstalledApps() {
        guard let data = UserDefaults.standard.data(forKey: Self.appsCacheKey),
              let cached = try? JSONDecoder().decode([CachedContainerApp].self, from: data),
              !cached.isEmpty else { return }

        let restored = cached.map { item in
            ContainerAppItem(
                id: item.id,
                name: item.name,
                bundleId: item.bundleId,
                version: item.version,
                folderName: item.folderName,
                dataUUID: item.dataUUID,
                appURL: applicationsDirectory.appendingPathComponent(item.folderName, isDirectory: true),
                iconImage: cachedIcon(for: item.folderName),
                sizeString: item.sizeString,
                installedDate: Date(timeIntervalSince1970: item.installedDate),
                dataDirectoryError: item.dataDirectoryError,
                isJITEnabled: item.isJITEnabled
            )
        }
        self.installedApps = sortAppsList(restored)
    }

    private func saveCachedInstalledApps(_ apps: [ContainerAppItem]) {
        let cached = apps.map { item in
            CachedContainerApp(
                id: item.id,
                name: item.name,
                bundleId: item.bundleId,
                version: item.version,
                folderName: item.folderName,
                dataUUID: item.dataUUID,
                sizeString: item.sizeString,
                installedDate: item.installedDate.timeIntervalSince1970,
                dataDirectoryError: item.dataDirectoryError,
                isJITEnabled: item.isJITEnabled
            )
        }
        if let data = try? JSONEncoder().encode(cached) {
            UserDefaults.standard.set(data, forKey: Self.appsCacheKey)
        }

        // 图标单独落盘缓存，保证下次启动首帧就能直接显示图标，而不是先显示占位再刷新
        for item in apps {
            if let icon = item.iconImage {
                storeIcon(icon, for: item.folderName)
            }
        }
        cleanupStaleIcons(keeping: Set(apps.map { $0.folderName }))
    }

    // MARK: - 图标磁盘缓存

    private var iconCacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("GnoixAppIcons", isDirectory: true)
    }

    private func iconCacheURL(for folderName: String) -> URL {
        iconCacheDirectory.appendingPathComponent(folderName + ".png", isDirectory: false)
    }

    private func cachedIcon(for folderName: String) -> UIImage? {
        let url = iconCacheURL(for: folderName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // UIImage(contentsOfFile:) 是惰性解码，真正绘制时才解 PNG，避免启动时集中解码
        return UIImage(contentsOfFile: url.path)
    }

    private func storeIcon(_ image: UIImage, for folderName: String) {
        let dir = iconCacheDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 控制尺寸，避免把 1024pt 原图写进缓存造成内存与磁盘浪费
        let maxSide: CGFloat = 300
        let longest = max(image.size.width, image.size.height)
        let target = longest > maxSide
            ? CGSize(width: image.size.width * maxSide / longest, height: image.size.height * maxSide / longest)
            : image.size
        guard target.width > 0, target.height > 0 else { return }

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        guard let data = rendered.pngData() else { return }
        try? data.write(to: iconCacheURL(for: folderName), options: .atomic)
    }

    private func cleanupStaleIcons(keeping folderNames: Set<String>) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: iconCacheDirectory, includingPropertiesForKeys: nil) else { return }
        let valid = Set(folderNames.map { $0 + ".png" })
        for file in files where !valid.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - 应用置顶、单应用启动模式与稳定排序

    public func recordAppOpened(_ app: ContainerAppItem) {
        lastOpenedDates[app.id] = Date().timeIntervalSince1970
        UserDefaults.standard.set(lastOpenedDates, forKey: Self.lastOpenedDatesKey)
        if sortOrder == .lastOpenedDesc {
            self.installedApps = sortAppsList(self.installedApps)
        }
    }

    public func launchMode(for app: ContainerAppItem) -> ContainerAppLaunchMode {
        if let raw = appLaunchModes[app.id], let mode = ContainerAppLaunchMode(rawValue: raw) {
            return mode
        }
        return .followGlobal
    }

    public func setLaunchMode(_ mode: ContainerAppLaunchMode, for app: ContainerAppItem) {
        if mode == .followGlobal {
            appLaunchModes.removeValue(forKey: app.id)
        } else {
            appLaunchModes[app.id] = mode.rawValue
        }
        UserDefaults.standard.set(appLaunchModes, forKey: Self.appLaunchModesKey)
        self.objectWillChange.send()
    }

    public func setSortOrder(_ order: ContainerAppSortOrder) {
        self.sortOrder = order
        UserDefaults.standard.set(order.rawValue, forKey: Self.appSortOrderKey)
        self.installedApps = sortAppsList(self.installedApps)
        self.objectWillChange.send()
    }

    private static func parseSizeMB(_ sizeString: String) -> Double {
        let trimmed = sizeString.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let numString = trimmed
            .replacingOccurrences(of: "GB", with: "")
            .replacingOccurrences(of: "MB", with: "")
            .replacingOccurrences(of: "KB", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard let value = Double(numString) else { return -1 }
        if trimmed.hasSuffix("GB") { return value * 1024.0 }
        if trimmed.hasSuffix("KB") { return value / 1024.0 }
        return value
    }

    public func isAppPinned(_ app: ContainerAppItem) -> Bool {
        return pinnedAppIDs.contains(app.id)
    }

    public func isAppPinned(id: String) -> Bool {
        return pinnedAppIDs.contains(id)
    }

    public func togglePinApp(_ app: ContainerAppItem) {
        togglePinApp(id: app.id)
    }

    public func togglePinApp(id: String) {
        if let idx = pinnedAppIDs.firstIndex(of: id) {
            pinnedAppIDs.remove(at: idx)
        } else {
            pinnedAppIDs.insert(id, at: 0)
        }
        UserDefaults.standard.set(pinnedAppIDs, forKey: Self.pinnedAppsKey)
        self.installedApps = sortAppsList(self.installedApps)
        self.objectWillChange.send()
    }

    public func setCustomAppOrder(_ ids: [String]) {
        let pinnedSet = Set(pinnedAppIDs)
        let incomingPinned = ids.filter { pinnedSet.contains($0) }
        if !incomingPinned.isEmpty {
            var nextPinned = pinnedAppIDs
            let subset = Set(incomingPinned)
            let positions = nextPinned.enumerated().filter { subset.contains($0.element) }.map(\.offset)
            if positions.count == incomingPinned.count {
                for (pos, id) in zip(positions, incomingPinned) {
                    nextPinned[pos] = id
                }
                if nextPinned != pinnedAppIDs {
                    self.pinnedAppIDs = nextPinned
                    UserDefaults.standard.set(nextPinned, forKey: Self.pinnedAppsKey)
                }
            }
        }

        self.customAppOrderIDs = ids
        UserDefaults.standard.set(ids, forKey: Self.customAppOrderKey)
        self.sortOrder = .custom
        UserDefaults.standard.set(ContainerAppSortOrder.custom.rawValue, forKey: Self.appSortOrderKey)
        self.installedApps = sortAppsList(self.installedApps)
        self.objectWillChange.send()
    }

    /// 图标模式网格拖动排序：按「置顶区」与「普通区」分别独立重排，
    /// 未展示的应用保持原有相对位置；调用方需将数据分身项 id 折叠为宿主应用 id。
    /// 仅当普通区顺序实际变化时才切换到 .custom，避免仅调整置顶顺序时覆盖当前排序规则。
    public func applyDisplayedCustomOrder(_ displayedOrderedIDs: [String]) {
        var deduped: [String] = []
        for id in displayedOrderedIDs where !deduped.contains(id) {
            deduped.append(id)
        }
        let pinnedSet = Set(pinnedAppIDs)
        let displayedPinned = deduped.filter { pinnedSet.contains($0) }
        let displayedUnpinned = deduped.filter { !pinnedSet.contains($0) }
        var didChange = false

        // 1. 置顶区：仅在 pinnedAppIDs 内按相对位置重排
        if displayedPinned.count >= 2 {
            var nextPinned = pinnedAppIDs
            let subset = Set(displayedPinned)
            let positions = nextPinned.enumerated().filter { subset.contains($0.element) }.map(\.offset)
            if positions.count == displayedPinned.count {
                for (pos, id) in zip(positions, displayedPinned) {
                    nextPinned[pos] = id
                }
                if nextPinned != pinnedAppIDs {
                    self.pinnedAppIDs = nextPinned
                    UserDefaults.standard.set(nextPinned, forKey: Self.pinnedAppsKey)
                    didChange = true
                }
            }
        }

        // 2. 普通区：仅在 customAppOrderIDs 内重排；若顺序未变则保留原有排序方式
        if !displayedUnpinned.isEmpty {
            var fullIDs = customAppOrderIDs
            if fullIDs.isEmpty {
                fullIDs = installedApps.map { $0.id }
            }
            for app in installedApps where !fullIDs.contains(app.id) {
                fullIDs.append(app.id)
            }
            let validUnpinned = displayedUnpinned.filter { fullIDs.contains($0) }
            let subset = Set(validUnpinned)
            let positions = fullIDs.enumerated().filter { subset.contains($0.element) }.map(\.offset)
            if positions.count == validUnpinned.count {
                let previousUnpinnedOrder = positions.map { fullIDs[$0] }
                if previousUnpinnedOrder != validUnpinned {
                    for (pos, id) in zip(positions, validUnpinned) {
                        fullIDs[pos] = id
                    }
                    self.customAppOrderIDs = fullIDs
                    UserDefaults.standard.set(fullIDs, forKey: Self.customAppOrderKey)
                    self.sortOrder = .custom
                    UserDefaults.standard.set(ContainerAppSortOrder.custom.rawValue, forKey: Self.appSortOrderKey)
                    didChange = true
                }
            }
        }

        if didChange {
            self.installedApps = sortAppsList(self.installedApps)
            self.objectWillChange.send()
        }
    }

    public func moveCustomAppOrder(fromOffsets source: IndexSet, toOffset destination: Int) {
        var currentIDs = customAppOrderIDs
        // 如果 currentIDs 为空，以当前 installedApps 的顺序初始化
        if currentIDs.isEmpty {
            currentIDs = installedApps.map { $0.id }
        } else {
            // 补全新增应用
            for app in installedApps where !currentIDs.contains(app.id) {
                currentIDs.append(app.id)
            }
        }
        currentIDs.move(fromOffsets: source, toOffset: destination)
        setCustomAppOrder(currentIDs)
    }

    public func moveAppUp(id: String) {
        var currentIDs = customAppOrderIDs
        if currentIDs.isEmpty {
            currentIDs = installedApps.map { $0.id }
        } else {
            for app in installedApps where !currentIDs.contains(app.id) {
                currentIDs.append(app.id)
            }
        }
        guard let index = currentIDs.firstIndex(of: id), index > 0 else { return }
        currentIDs.swapAt(index, index - 1)
        setCustomAppOrder(currentIDs)
    }

    public func moveAppDown(id: String) {
        var currentIDs = customAppOrderIDs
        if currentIDs.isEmpty {
            currentIDs = installedApps.map { $0.id }
        } else {
            for app in installedApps where !currentIDs.contains(app.id) {
                currentIDs.append(app.id)
            }
        }
        guard let index = currentIDs.firstIndex(of: id), index < currentIDs.count - 1 else { return }
        currentIDs.swapAt(index, index + 1)
        setCustomAppOrder(currentIDs)
    }

    public func resetCustomAppOrder() {
        self.customAppOrderIDs = []
        UserDefaults.standard.removeObject(forKey: Self.customAppOrderKey)
        self.sortOrder = .installDateDesc
        UserDefaults.standard.set(ContainerAppSortOrder.installDateDesc.rawValue, forKey: Self.appSortOrderKey)
        self.installedApps = sortAppsList(self.installedApps)
        self.objectWillChange.send()
    }

    public func sortAppsList(_ list: [ContainerAppItem]) -> [ContainerAppItem] {
        return list.sorted { a, b in
            // 置顶区在所有排序模式下始终位于普通区之前，各自区域内独立排序
            let aPinnedIndex = pinnedAppIDs.firstIndex(of: a.id)
            let bPinnedIndex = pinnedAppIDs.firstIndex(of: b.id)

            if let aPin = aPinnedIndex, let bPin = bPinnedIndex {
                return aPin < bPin
            } else if aPinnedIndex != nil {
                return true
            } else if bPinnedIndex != nil {
                return false
            }

            switch sortOrder {
                case .lastOpenedDesc:
                    let aOpened = lastOpenedDates[a.id] ?? 0
                    let bOpened = lastOpenedDates[b.id] ?? 0
                    if aOpened != bOpened {
                        return aOpened > bOpened
                    }
                    if a.installedDate != b.installedDate {
                        return a.installedDate > b.installedDate
                    }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                case .installDateDesc:
                    if a.installedDate != b.installedDate {
                        return a.installedDate > b.installedDate
                    }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                case .installDateAsc:
                    if a.installedDate != b.installedDate {
                        return a.installedDate < b.installedDate
                    }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                case .nameAsc:
                    let cmp = a.name.localizedStandardCompare(b.name)
                    if cmp != .orderedSame {
                        return cmp == .orderedAscending
                    }
                    return a.installedDate > b.installedDate
                case .nameDesc:
                    let cmp = a.name.localizedStandardCompare(b.name)
                    if cmp != .orderedSame {
                        return cmp == .orderedDescending
                    }
                    return a.installedDate > b.installedDate
                case .sizeDesc:
                    let aSize = Self.parseSizeMB(a.sizeString)
                    let bSize = Self.parseSizeMB(b.sizeString)
                    if aSize != bSize {
                        return aSize > bSize
                    }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                case .sizeAsc:
                    let aSize = Self.parseSizeMB(a.sizeString)
                    let bSize = Self.parseSizeMB(b.sizeString)
                    if aSize != bSize {
                        return aSize < bSize
                    }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                case .custom:
                    let aCustomIndex = customAppOrderIDs.firstIndex(of: a.id)
                    let bCustomIndex = customAppOrderIDs.firstIndex(of: b.id)
                    if let aIdx = aCustomIndex, let bIdx = bCustomIndex {
                        return aIdx < bIdx
                    } else if aCustomIndex != nil {
                        return true
                    } else if bCustomIndex != nil {
                        return false
                    } else {
                        return a.installedDate > b.installedDate
                    }
            }
        }
    }

    private func getOrRecordInstallDate(for appBundleURL: URL) -> Date {
        let appId = appBundleURL.lastPathComponent
        var dict = UserDefaults.standard.dictionary(forKey: Self.installDatesKey) as? [String: Double] ?? [:]
        if let savedTimestamp = dict[appId] {
            return Date(timeIntervalSince1970: savedTimestamp)
        }

        let resourceValues = try? appBundleURL.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let date = resourceValues?.creationDate ?? resourceValues?.contentModificationDate ?? Date()
        dict[appId] = date.timeIntervalSince1970
        UserDefaults.standard.set(dict, forKey: Self.installDatesKey)
        return date
    }

    // MARK: - 扫描已安装的沙盒容器应用

    private var lastScannedAppsFingerprint: String = ""

    /// Keychain 组撞号修复：两个容器同组会共享登录态（多开串号）。
    /// 保留先到者，其余重新分配空闲组（下次启动生效，需重新登录）。
    public func repairDuplicateKeychainGroups() {
        let fm = FileManager.default
        let base = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Data/Application", isDirectory: true)
        guard let dirs = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
        var owner: [Int: String] = [:]
        var used = Set<Int>()
        var duplicates: [(URL, [String: Any])] = []
        for dir in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let url = dir.appendingPathComponent("LCContainerInfo.plist")
            guard let data = try? Data(contentsOf: url),
                  let info = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else { continue }
            let group = (info["keychainGroupId"] as? NSNumber)?.intValue ?? 0
            if owner[group] == nil {
                owner[group] = dir.lastPathComponent
                used.insert(group)
            } else {
                duplicates.append((url, info))
            }
        }
        for (url, var info) in duplicates {
            guard let free = (0..<128).first(where: { !used.contains($0) }) else { break }
            used.insert(free)
            info["keychainGroupId"] = NSNumber(value: free)
            if let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0) {
                try? data.write(to: url, options: .atomic)
            }
            NSLog("[Container] 🔑 Keychain 组撞号修复 %@ -> 组 %d", url.deletingLastPathComponent().lastPathComponent, free)
        }
    }

    /// 存量清理：独立分身曾继承源应用的数据容器清单（正交性污染）。
    /// 移除指向其他应用默认容器的条目，只保留本应用自己的。
    public func repairInheritedContainerLists() {
        let fm = FileManager.default
        guard let subdirs = try? fm.contentsOfDirectory(at: applicationsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
        var ownerByUUID: [String: String] = [:]
        var infos: [(folder: String, info: [String: Any])] = []
        for dir in subdirs where dir.pathExtension == "app" {
            guard let info = GnoixContainerService.shared.readAppInfo(folderName: dir.lastPathComponent) else { continue }
            infos.append((dir.lastPathComponent, info))
            if let uuid = info["LCDataUUID"] as? String { ownerByUUID[uuid] = dir.lastPathComponent }
        }
        for (folder, var info) in infos {
            guard var list = info["GnoixDataContainers"] as? [[String: Any]] else { continue }
            let own = info["LCDataUUID"] as? String
            let before = list.count
            list.removeAll { entry in
                guard let uuid = entry["uuid"] as? String, uuid != own,
                      let owner = ownerByUUID[uuid], owner != folder else { return false }
                return true
            }
            if list.count != before {
                info["GnoixDataContainers"] = list
                _ = GnoixContainerService.shared.writeAppInfo(folderName: folder, info: info)
                NSLog("[Container] 🧹 清理分身继承的容器清单 %@ (%d->%d)", folder, before, list.count)
            }
        }
    }

    public func scanInstalledApps(force: Bool = true) {
        let fm = FileManager.default
        let appsDir = applicationsDirectory

        guard let subdirs = try? fm.contentsOfDirectory(at: appsDir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) else {
            if !self.installedApps.isEmpty {
                self.installedApps = []
            }
            lastScannedAppsFingerprint = "empty"
            return
        }

        if !force {
            let currentFingerprint = subdirs
                .sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                .map { url -> String in
                    let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
                    return "\(url.lastPathComponent):\(Int(mod))"
                }
                .joined(separator: "|")
            if currentFingerprint == lastScannedAppsFingerprint {
                return
            }
        }

        repairDuplicateKeychainGroups()
        repairInheritedContainerLists()
        ContainerDataProfileManager.shared.invalidateProfileNameCache()

        // 自动平铺迁移：如果检测到旧版嵌套 Documents/Applications/<UUID>/*.app，自动平铺移动至 Documents/Applications/*.app
        for folderURL in subdirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else { continue }
            if folderURL.pathExtension.lowercased() != "app" {
                if let nestedApp = (try? fm.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil))?.first(where: { $0.pathExtension.lowercased() == "app" }) {
                    let targetURL = appsDir.appendingPathComponent(nestedApp.lastPathComponent)
                    try? fm.removeItem(at: targetURL)
                    try? fm.moveItem(at: nestedApp, to: targetURL)
                    try? fm.removeItem(at: folderURL)
                    NSLog("[GnoixContainer] 🚚 成功将历史嵌套容器应用迁移至标准目录: %@", targetURL.lastPathComponent)
                }
            }
        }

        // 检查是否有上次 LiveContainer 运行报错并仅消费一次
        let errKey = UserDefaults.standard.string(forKey: UDKey.Container.lastReportedError) != nil ? UDKey.Container.lastReportedError : "error"
        if let lastErr = UserDefaults.standard.string(forKey: errKey), !lastErr.isEmpty {
            NSLog("[GnoixContainer] ⚠️ 发现 LiveContainer 上次崩溃/错误信息: %@", lastErr)
            UserDefaults.standard.removeObject(forKey: errKey)
        }

        // 重新扫描平铺后的标准应用包
        guard let validEntries = try? fm.contentsOfDirectory(at: appsDir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) else {
            self.installedApps = []
            return
        }

        var apps: [ContainerAppItem] = []

        for appBundleURL in validEntries {
            guard appBundleURL.pathExtension.lowercased() == "app" else { continue }

            let infoPlistURL = appBundleURL.appendingPathComponent("Info.plist")
            guard let infoData = try? Data(contentsOf: infoPlistURL),
                  var plist = (try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)) as? [String: Any] else {
                continue
            }

            // 自动自愈：如果 Info.plist 的 CFBundleIdentifier 之前被误篡改为宿主包名，优先从 LCOrignalBundleIdentifier 恢复
            let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
            if let curBundleId = plist["CFBundleIdentifier"] as? String,
               (curBundleId == hostBundleId || curBundleId.hasPrefix("cn.oily.Gnoix")),
               let origId = plist["LCOrignalBundleIdentifier"] as? String,
               !origId.isEmpty, !origId.hasPrefix("cn.oily.Gnoix") {
                plist["CFBundleIdentifier"] = origId
                if let repairedData = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                    try? repairedData.write(to: infoPlistURL, options: .atomic)
                    NSLog("[GnoixContainer] 🩹 成功自动修复 %@ 的 CFBundleIdentifier -> %@", appBundleURL.lastPathComponent, origId)
                    try? fm.removeItem(at: appBundleURL.appendingPathComponent(".gnoix_signed_tag"))
                }
            }

            var rawName = self.resolveAppOriginalName(bundleURL: appBundleURL, plist: plist)

            // 清洗历史带括号的分身文案，去除括号与分身字样，保持名称纯粹干净
            if rawName.contains("分身") {
                rawName = rawName.replacingOccurrences(of: #"\s*\(分身\s*(\d+)\)"#, with: " $1", options: .regularExpression)
                rawName = rawName.replacingOccurrences(of: #"\s*\(分身\)"#, with: " 2", options: .regularExpression)
                rawName = rawName.replacingOccurrences(of: "分身", with: "")
            }
            let displayName = rawName.trimmingCharacters(in: .whitespaces)

            let bundleId = (plist["CFBundleIdentifier"] as? String) ?? "com.unknown.app"
            let version = (plist["CFBundleShortVersionString"] as? String) ?? "1.0"

            // 读取或初始化 LCAppInfo.plist（统一经 GnoixContainerService -> 官方 LCAppInfo 模型）
            let lcFolderName = appBundleURL.lastPathComponent
            let signTagURL = appBundleURL.appendingPathComponent(".gnoix_signed_tag")
            let hasSignedTag = fm.fileExists(atPath: signTagURL.path)

            var dataUUID = ""
            var lcDict: [String: Any] = GnoixContainerService.shared.readAppInfo(folderName: lcFolderName) ?? [:]
            var isAlreadyProvisioned = false
            if let uuid = lcDict["LCDataUUID"] as? String, !uuid.isEmpty, UUID(uuidString: uuid) != nil {
                dataUUID = uuid
                if (lcDict["LCPatchRevision"] as? Int) == 7 && hasSignedTag {
                    isAlreadyProvisioned = true
                }
            } else if let selected = lcDict[UDKey.Container.selectedContainer] as? String, !selected.isEmpty {
                dataUUID = selected
            } else if let containers = lcDict["LCContainers"] as? [[String: Any]],
                      let first = containers.first,
                      let folder = first["folderName"] as? String, !folder.isEmpty {
                dataUUID = folder
            }

            // 极速路径：仅对尚未完成初始化或缺少签名标签的应用执行主二进制 Mach-O 检查与 LCAppInfo.plist 重写，杜绝主线程重复打开二进制文件
            if isAlreadyProvisioned {
                let userCustomCompat = (lcDict["GnoixUserCustomCompat"] as? Bool) == true
                var needsUpdate = false
                if !userCustomCompat {
                    // 对齐官方 LiveContainer：微信/企业微信等大型 App 严禁篡改 CFBundleIdentifier 为宿主 ID，默认统一为 false
                    if (lcDict["doUseLCBundleId"] as? Bool) == true {
                        lcDict["doUseLCBundleId"] = false
                        needsUpdate = true
                    }
                    if let execName = plist["CFBundleExecutable"] as? String, !execName.isEmpty {
                        let execPath = appBundleURL.appendingPathComponent(execName).path
                        if Self.applyAutoSpoofSDKVersionIfNeeded(to: &lcDict, executablePath: execPath) {
                            needsUpdate = true
                        }
                    }
                }
                // 自动修复：如果客态自身的 Info.plist 曾被改写为宿主 ID，恢复为其真实原始 Bundle ID
                let guestInfoPlistURL = appBundleURL.appendingPathComponent("Info.plist")
                if let rawBundleId = lcDict["LCOrignalBundleIdentifier"] as? String, !rawBundleId.isEmpty,
                   let plistData = try? Data(contentsOf: guestInfoPlistURL),
                   var guestPlist = (try? PropertyListSerialization.propertyList(from: plistData, options: .mutableContainersAndLeaves, format: nil)) as? [String: Any],
                   let currentBundleId = guestPlist["CFBundleIdentifier"] as? String,
                   currentBundleId != rawBundleId {
                    guestPlist["CFBundleIdentifier"] = rawBundleId
                    if let newPlistData = try? PropertyListSerialization.data(fromPropertyList: guestPlist, format: .xml, options: 0) {
                        try? newPlistData.write(to: guestInfoPlistURL, options: .atomic)
                        try? fm.removeItem(at: signTagURL) // 触发切片重签
                        NSLog("[GnoixContainer] 🔄 成功将客态 Info.plist 的 CFBundleIdentifier 还原为原生真实 ID: %@", rawBundleId)
                    }
                }
                if needsUpdate {
                    _ = GnoixContainerService.shared.writeAppInfo(folderName: lcFolderName, info: lcDict)
                }
            } else {
                if let execName = plist["CFBundleExecutable"] as? String {
                    let execURL = appBundleURL.appendingPathComponent(execName)
                    if fm.fileExists(atPath: execURL.path) {
                        if !LCMachOHelper.isMachOProperlyPatchedDylib(execURL.path) {
                            try? LCMachOHelper.patchExecutable(forContainer: execURL.path)
                            try? fm.removeItem(at: signTagURL)
                        }
                        chmod(execURL.path, 0o755)
                        lcDict["segCountMismatch"] = LCMachOHelper.hasChainedFixupsSegmentCountMismatch(execURL.path)
                    }
                }
                if dataUUID.isEmpty || UUID(uuidString: dataUUID) == nil {
                    dataUUID = UUID().uuidString
                    lcDict["LCDataUUID"] = dataUUID
                    lcDict[UDKey.Container.selectedContainer] = dataUUID
                    lcDict["LCContainers"] = [["folderName": dataUUID, "name": "Default"]]
                } else {
                    lcDict["LCDataUUID"] = dataUUID
                    if (lcDict[UDKey.Container.selectedContainer] as? String)?.isEmpty != false {
                        lcDict[UDKey.Container.selectedContainer] = dataUUID
                    }
                }
                lcDict["LCOrignalBundleIdentifier"] = bundleId
                lcDict["LCPatchRevision"] = 7
                lcDict["bundlePath"] = appBundleURL.lastPathComponent
                lcDict["isSharedApp"] = false
                let execName = (plist["CFBundleExecutable"] as? String) ?? ""
                let execPath = execName.isEmpty ? nil : appBundleURL.appendingPathComponent(execName).path
                Self.preserveOrDefaultCompatFlags(in: &lcDict, executablePath: execPath)

                _ = GnoixContainerService.shared.writeAppInfo(folderName: lcFolderName, info: lcDict)
            }

            let isJITEnabled = (lcDict["isJITNeeded"] as? Bool) ?? (lcDict["isJITEnabled"] as? Bool) ?? false

            var dataDirectoryError: String?
            do {
                _ = try Self.createContainerDataDirectory(uuid: dataUUID, bundleId: bundleId, baseDirectory: self.dataDirectory, fileManager: fm)
            } catch {
                dataDirectoryError = error.localizedDescription
                NSLog("[GnoixContainer] 容器 %@ 数据目录初始化失败: %@", appBundleURL.lastPathComponent, error.localizedDescription)
            }

            // 提取应用图标
            let iconImage = extractAppIcon(bundleURL: appBundleURL, plist: plist)

            // 计算占用空间大小 (优先从持久化缓存中读取，杜绝每次切页重复计算)
            let installDate = getOrRecordInstallDate(for: appBundleURL)
            let sizeStr = Self.getCachedSize(for: appBundleURL) ?? "计算中..."

            let item = ContainerAppItem(
                id: appBundleURL.lastPathComponent,
                name: displayName,
                bundleId: bundleId,
                version: version,
                folderName: appBundleURL.lastPathComponent, // 保证为 "AppName.app"
                dataUUID: dataUUID,
                appURL: appBundleURL,
                iconImage: iconImage,
                sizeString: sizeStr,
                installedDate: installDate,
                dataDirectoryError: dataDirectoryError,
                isJITEnabled: isJITEnabled
            )
            apps.append(item)
        }

        self.installedApps = sortAppsList(apps)
        saveCachedInstalledApps(apps)
        invalidateTweakCountCache(for: nil)
        prewarmTweakCounts(for: apps)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            ContainerShortcutManager.shared.updateQuickActions(apps: self.installedApps)
        }
        self.lastScannedAppsFingerprint = validEntries
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            .map { url -> String in
                let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
                return "\(url.lastPathComponent):\(Int(mod))"
            }
            .joined(separator: "|")

        // 仅对从未计算过体积的全新应用在后台静默计算一次，随后永久持久化缓存
        let pendingApps = apps.filter { Self.getCachedSize(for: $0.appURL) == nil }
        if !pendingApps.isEmpty {
            Task.detached(priority: .utility) {
                var calculatedSizes: [String: String] = [:]
                for app in pendingApps {
                    let formatted = Self.calculateDirectorySizeAsync(url: app.appURL)
                    calculatedSizes[app.id] = formatted
                }
                await MainActor.run {
                    for app in pendingApps {
                        if let size = calculatedSizes[app.id] {
                            Self.setCachedSize(size, for: app.appURL)
                        }
                    }
                    let updated = self.installedApps.map { item in
                        if let newSize = calculatedSizes[item.id] {
                            return ContainerAppItem(
                                id: item.id,
                                name: item.name,
                                bundleId: item.bundleId,
                                version: item.version,
                                folderName: item.folderName,
                                dataUUID: item.dataUUID,
                                appURL: item.appURL,
                                iconImage: item.iconImage,
                                sizeString: newSize,
                                installedDate: item.installedDate,
                                dataDirectoryError: item.dataDirectoryError,
                                isJITEnabled: item.isJITEnabled
                            )
                        }
                        return item
                    }
                    self.installedApps = self.sortAppsList(updated)
                }
            }
        }
    }

    // MARK: - 设置应用 JIT 模式偏好

    public func setJITEnabled(_ enabled: Bool, for app: ContainerAppItem) {
        _ = GnoixContainerService.shared.updateAppInfo(
            folderName: app.folderName,
            updates: ["isJITNeeded": enabled, "isJITEnabled": enabled]
        )

        if let index = self.installedApps.firstIndex(where: { $0.id == app.id }) {
            let old = self.installedApps[index]
            self.installedApps[index] = ContainerAppItem(
                id: old.id,
                name: old.name,
                bundleId: old.bundleId,
                version: old.version,
                folderName: old.folderName,
                dataUUID: old.dataUUID,
                appURL: old.appURL,
                iconImage: old.iconImage,
                sizeString: old.sizeString,
                installedDate: old.installedDate,
                dataDirectoryError: old.dataDirectoryError,
                isJITEnabled: enabled
            )
            self.objectWillChange.send()
        }
    }

    // MARK: - 统一解析容器签名凭证 (消除 install 与 resign 重复瀑布流)

    private func resolveActiveSigningCredentials() async -> (p12Data: Data?, password: String, tempURL: URL?) {
        var p12Password = Self.loadJITLessCertificatePassword()
        if p12Password.isEmpty {
            p12Password = UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword) ?? ""
        }
        var p12Data: Data? = UserDefaults.standard.data(forKey: UDKey.Container.certificateData)
        if let data = p12Data, data.count >= 500, data.first == 0x30 {
            if !ZSignBridge.verifyP12Data(data, password: p12Password),
               let legacyPass = Self.findValidPassword(for: data, preferredPass: p12Password) {
                // 存量硬编码密码证书读取兼容（迁移到正确密码槽后继续重签）
                p12Password = legacyPass
                SecureStore.set(legacyPass, for: Self.jitLessCertPasswordKeychainKey)
                UserDefaults.standard.set(legacyPass, forKey: UDKey.Container.certificatePassword)
            }
        }
        if let data = p12Data, (data.count < 500 || data.first != 0x30 || !ZSignBridge.verifyP12Data(data, password: p12Password)) {
            Self.backupCurrentCertificateToPrevSlot()
            UserDefaults.standard.removeObject(forKey: UDKey.Container.certificateData)
            UserDefaults.standard.removeObject(forKey: UDKey.Container.certificatePassword)
            p12Data = nil
        }
        var tempP12URL: URL? = nil

        if p12Data == nil, let (kcData, kcPass) = Self.searchKeychainForSigningCertificate() {
            p12Data = kcData
            p12Password = kcPass
            saveJITLessCertificate(p12Data: kcData, password: kcPass)
        }

        if p12Data == nil && AppleAuthService.shared.getStoredSessionToken() != nil {
            let anisetteURL = AutoSignConfig.loadCurrent().anisetteServerURL
            if let (fData, pass, _) = try? await AppleAuthService.shared.fetchOrCreateDevelopmentCertificateP12(password: GnoixContainerManager.getOrCreateRandomJITLessPassword(), anisetteServerURL: anisetteURL),
               ZSignBridge.verifyP12Data(fData, password: pass) {
                p12Data = fData
                p12Password = pass
                saveJITLessCertificate(p12Data: fData, password: pass)
            }
        }

        if p12Data == nil {
            let targetAppleID = currentAppleID
            if !targetAppleID.isEmpty {
                if let (exportedURL, pass) = try? await SigningBackendRegistry.shared.current.exportP12File(appleID: targetAppleID),
                   let expData = try? Data(contentsOf: exportedURL), expData.count >= 500 && expData.first == 0x30 {
                    p12Data = expData
                    p12Password = pass
                    tempP12URL = exportedURL
                    saveJITLessCertificate(p12Data: expData, password: pass)
                }
            }
        }

        if p12Data == nil,
           let creds = SigningEngine.shared.getActiveCustomSigningCredentialsData(),
           Self.isCustomP12CompatibleWithHost(p12Data: creds.p12Data, password: creds.password) {
            p12Data = creds.p12Data
            p12Password = creds.password
        }

        // 6. 五路皆空时的宿主证书自动捕获回退（对齐上游 LiveContainer 的宿主证书思路）：
        //    vendored 核心 LCSharedUtils 只暴露 certificatePassword / teamIdentifier，且宿主二进制的
        //    代码签名中只有证书、没有私钥，无法反推 P12；因此捕获面落在宿主证书的本地留存副本上——
        //    依次尝试 Keychain 镜像自愈 → .prev 备份槽 → Documents/cert.p12 + pass.txt (LC 标准文件)，
        //    任一命中并通过密码校验即经 saveJITLessCertificate 写入容器证书槽并作为本次凭证；
        //    全部落空才返回空，交由安装侧的装签解耦 (待签名标记) 承接，不再直接拒装。
        if p12Data == nil {
            Self.ensureMainCertificateStoreHealed()
            if let healed = UserDefaults.standard.data(forKey: UDKey.Container.certificateData),
               healed.count >= 500 && healed.first == 0x30 {
                let healedPass = Self.loadJITLessCertificatePassword()
                if ZSignBridge.verifyP12Data(healed, password: healedPass) {
                    p12Data = healed
                    p12Password = healedPass
                    NSLog("[GnoixContainer] 🔏 证书兜底命中: Keychain 镜像自愈恢复的免 JIT 证书")
                }
            }
        }

        if p12Data == nil,
           let prev = Self.loadPreviousCertificate(),
           prev.p12Data.count >= 500 && prev.p12Data.first == 0x30 {
            var prevPassCandidates: [String] = []
            if !prev.password.isEmpty { prevPassCandidates.append(prev.password) }
            let kcPass = Self.loadJITLessCertificatePassword()
            if !kcPass.isEmpty && !prevPassCandidates.contains(kcPass) {
                prevPassCandidates.append(kcPass)
            }
            if !prevPassCandidates.contains("") {
                prevPassCandidates.append("")
            }
            // 仅用于存量硬编码密码证书的迁移/重签读取兼容
            if let legacyPass = Self.findValidPassword(for: prev.p12Data, preferredPass: prevPassCandidates.first) {
                if !prevPassCandidates.contains(legacyPass) { prevPassCandidates.append(legacyPass) }
            }
            for cand in prevPassCandidates where ZSignBridge.verifyP12Data(prev.p12Data, password: cand) {
                p12Data = prev.p12Data
                p12Password = cand
                saveJITLessCertificate(p12Data: prev.p12Data, password: cand)
                NSLog("[GnoixContainer] 🔏 证书兜底命中: Vault .prev 备份槽证书已恢复到容器证书槽")
                break
            }
        }
        // 第 3 批 hotd0g：不再读取 Documents/cert.p12 + pass.txt 明文双文件轨

        return (p12Data, p12Password, tempP12URL)
    }

    /// 快速预检待导入的 IPA 是否与容器内已安装的应用同名或同 Bundle ID
    public func findMatchingInstalledApp(forIPA ipaURL: URL) -> ContainerAppItem? {
        guard !installedApps.isEmpty else { return nil }
        let ipaBase = ipaURL.deletingPathExtension().lastPathComponent.lowercased()
        if let byName = installedApps.first(where: {
            let cleanName = $0.name.lowercased()
            let folderBase = ($0.folderName as NSString).deletingPathExtension.lowercased()
            return (!cleanName.isEmpty && ipaBase.contains(cleanName)) || (!folderBase.isEmpty && ipaBase == folderBase)
        }) {
            return byName
        }
        return nil
    }

    // MARK: - 安装 IPA 到容器沙盒 (0 桌面名额消耗，导入同名/同 Bundle ID 应用自动原位覆盖升级并 100% 保留沙盒存档)

    public func installIPAIntoContainer(
        ipaURL: URL,
        overwriteTargetApp: ContainerAppItem? = nil,
        overrideDisplayName: String? = nil,
        installSettings: PreInstallSettings? = nil
    ) async -> (success: Bool, message: String) {
        isProcessing = true
        progressText = overwriteTargetApp != nil ? "正在准备覆盖升级《\(overwriteTargetApp!.name)》..." : "正在准备沙盒容器环境..."
        progressValue = 0.10

        let targetAppsDir = applicationsDirectory
        let targetDataDir = dataDirectory
        let sharedTweaksDir = self.sharedTweaksDirectory
        let currentInstalledApps = self.installedApps
        defer {
            installSettings?.cleanupStagedTweaks()
        }

        // 1. 统一提取签名所需的凭证与描述文件
        let (p12Data, p12Password, tempP12URL) = await resolveActiveSigningCredentials()
        let provisionPath = getEffectiveContainerProvisionPath()

        // 2. 将耗时极大的解压、Mach-O 补丁、ZSign 签名移入后台线程执行，彻底避免主线程挂起导致系统将 UIDocumentPicker 判定超时而强制断开
        let result: (success: Bool, message: String) = await Task.detached(priority: .userInitiated) { [weak self] () -> (Bool, String) in
            let fm = FileManager.default
            let tempExtractDir = fm.temporaryDirectory.appendingPathComponent("ContainerExtract_\(UUID().uuidString)", isDirectory: true)
            var destinationAppURL: URL?
            var destinationDataURL: URL?
            var backupAppURL: URL?
            var installCompleted = false
            var isOverwritingExisting = (overwriteTargetApp != nil)
            var reusedPreservedData = false

            defer {
                if !installCompleted {
                    if let destinationAppURL { try? fm.removeItem(at: destinationAppURL) }
                    if let backup = backupAppURL, let target = destinationAppURL {
                        try? fm.moveItem(at: backup, to: target)
                    }
                    if !isOverwritingExisting && !reusedPreservedData, let destinationDataURL {
                        try? fm.removeItem(at: destinationDataURL)
                    }
                } else if let backup = backupAppURL {
                    try? fm.removeItem(at: backup)
                }
                try? fm.removeItem(at: tempExtractDir)
                if let tempP = tempP12URL {
                    try? fm.removeItem(at: tempP)
                }
                if ipaURL.path.contains("ContainerImports") {
                    try? fm.removeItem(at: ipaURL)
                }
            }

            do {
                try fm.createDirectory(at: tempExtractDir, withIntermediateDirectories: true)

                // 非致命问题统一收集为警告，随安装结果消息一并提示（不新造 UI 通道）
                var installWarnings: [String] = []
                // 装签解耦标记：签名未完成时应用照常安装，LCAppInfo 写 GnoixPendingSign，首次启动补签
                var pendingSign = false

                await MainActor.run {
                    self?.progressText = "正在后台解压应用安装包..."
                    self?.progressValue = 0.25
                }

                // 1. 容错解压 IPA（对齐 IPAParserService：跳过 __MACOSX、兼容重复 ZIP 条目、skipCRC32 与软链，避免第三方重打包 IPA 报 Code=516）
                guard let archive = Archive(url: ipaURL, accessMode: .read) else {
                    let msg = "无法读取 IPA 压缩包（文件可能损坏或尚未下载完成）"
                    NSLog("[GnoixContainer] ❌ %@", msg)
                    GnoixWriteContainerBootLog("❌ 容器安装失败: \(msg) (\(ipaURL.lastPathComponent))")
                    return (false, msg)
                }
                // 使用纯粹词法规范化路径（.standardized），绝不使用 .standardizedFileURL，
                // 避免 iOS 上已存在目录被剥离 /private 前缀（/var/...）而未创建子文件仍保留 /private/var/... 导致前缀校验全部误判跳过！
                IPAParserService.extractIPAArchive(archive, to: tempExtractDir, logPrefix: "[GnoixContainer]")

                await MainActor.run {
                    self?.progressText = "正在解析应用二进制配置..."
                    self?.progressValue = 0.45
                }

                // 兼容大小写 Payload / payload 目录以及单层嵌套目录
                let topLevelItems = (try? fm.contentsOfDirectory(at: tempExtractDir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
                let payloadDir: URL = topLevelItems.first(where: { $0.lastPathComponent.caseInsensitiveCompare("Payload") == .orderedSame })
                    ?? tempExtractDir.appendingPathComponent("Payload", isDirectory: true)
                let appFolderOpt: URL? = (try? fm.contentsOfDirectory(at: payloadDir, includingPropertiesForKeys: nil))?.first(where: { $0.pathExtension.lowercased() == "app" })
                    ?? topLevelItems.first(where: { $0.pathExtension.lowercased() == "app" })
                guard let appFolder = appFolderOpt else {
                    let msg = "IPA 内部未检测到有效的 Payload/*.app 目录"
                    NSLog("[GnoixContainer] ❌ %@ (file=%@, topLevel=%@)", msg, ipaURL.lastPathComponent, topLevelItems.map(\.lastPathComponent).joined(separator: ","))
                    GnoixWriteContainerBootLog("❌ 容器安装失败: \(msg) (\(ipaURL.lastPathComponent))")
                    return (false, msg)
                }

                let infoPlistURL = appFolder.appendingPathComponent("Info.plist")
                guard let infoData = try? Data(contentsOf: infoPlistURL),
                      let plist = (try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)) as? [String: Any] else {
                    let msg = "无法读取应用 Info.plist 配置"
                    NSLog("[GnoixContainer] ❌ %@ (file=%@, app=%@)", msg, ipaURL.lastPathComponent, appFolder.lastPathComponent)
                    GnoixWriteContainerBootLog("❌ 容器安装失败: \(msg) (\(ipaURL.lastPathComponent))")
                    return (false, msg)
                }

                let rawBundleId = (plist["CFBundleIdentifier"] as? String) ?? "com.unknown.app"
                let ipaFileName = ipaURL.deletingPathExtension().lastPathComponent
                let cleanedOverrideName = overrideDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let appName = cleanedOverrideName.isEmpty
                    ? Self.resolveAppOriginalName(bundleURL: appFolder, plist: plist, fallbackIPAFileName: ipaFileName)
                    : cleanedOverrideName

                guard let executableName = plist["CFBundleExecutable"] as? String else {
                    let msg = "应用未指定主可执行文件名 (CFBundleExecutable)"
                    NSLog("[GnoixContainer] ❌ %@ (file=%@)", msg, ipaURL.lastPathComponent)
                    GnoixWriteContainerBootLog("❌ 容器安装失败: \(msg) (\(ipaURL.lastPathComponent))")
                    return (false, msg)
                }

                let executableURL = appFolder.appendingPathComponent(executableName)
                guard fm.fileExists(atPath: executableURL.path) else {
                    let msg = "未找到应用主可执行二进制: \(executableName)"
                    NSLog("[GnoixContainer] ❌ %@ (file=%@)", msg, ipaURL.lastPathComponent)
                    GnoixWriteContainerBootLog("❌ 容器安装失败: \(msg) (\(ipaURL.lastPathComponent))")
                    return (false, msg)
                }

                // 2.-1 加密 / 架构预检（在 Mach-O 动态库化之前）：提前给出明确人话错误，
                // 避免加密包在转换 / 签名阶段模糊失败、32 位包出现"装上即崩"
                let preflightStatus = LCMachOHelper.containerPreflightStatus(forExecutable: executableURL.path)
                if preflightStatus == .encrypted {
                    throw NSError(
                        domain: "GnoixContainer",
                        code: -103,
                        userInfo: [NSLocalizedDescriptionKey: "该应用已加密（FairPlay），需要脱壳后的 IPA 才能安装到沙盒"]
                    )
                }
                if preflightStatus == .noARM64Slice {
                    throw NSError(
                        domain: "GnoixContainer",
                        code: -104,
                        userInfo: [NSLocalizedDescriptionKey: "该应用为 32 位应用（无 arm64 切片），当前沙盒容器不支持运行 32 位应用"]
                    )
                }

                // 2.0 在搬迁覆盖现有应用前，先在唯一临时目录检测越狱专属强依赖（避免命中旧路径缓存）
                // 对齐上游 LiveContainer 并与启动侧统一口径：越狱专属依赖不再硬拒装——依赖缺失属于
                // 启动 / 运行期问题，此处仅记录警告并随安装结果提示，安装照常继续。
                let unsupportedDeps = LCMachOHelper.unsupportedJailbreakDependencies(inBundle: appFolder.path)
                if !unsupportedDeps.isEmpty {
                    let previewDeps = unsupportedDeps.prefix(3).joined(separator: "\n• ")
                    NSLog("[GnoixContainer] ⚠️ 检测到越狱专属依赖（已降级为警告，继续安装）: %@", unsupportedDeps.joined(separator: ", "))
                    GnoixWriteContainerBootLog("⚠️ 容器安装警告: 《\(appName)》包含越狱专属依赖（继续安装）: \(unsupportedDeps.joined(separator: ", "))")
                    installWarnings.append("该应用包含越狱专属依赖库，沙盒内可能无法启动或相关功能不可用：\n• \(previewDeps)")
                }

                // 2. 准备目标安装目录：导入 IPA 时若检测到同 Bundle ID 或同名已安装应用，自动执行原位覆盖升级（100% 保留原有 dataUUID 和沙盒数据存档），绝不额外多开（多开分身统一由详情页「创建多开分身」负责）
                try? fm.createDirectory(at: targetAppsDir, withIntermediateDirectories: true)
                let cleanBaseName = appName
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: ":", with: "_")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let baseFolder = cleanBaseName.isEmpty ? "App" : cleanBaseName
                let defaultCandidateFolder = "\(baseFolder).app"

                let forceCloneInstall = (overwriteTargetApp == nil && installSettings?.sandboxMode == .independentClone)
                let resolvedOverwriteTarget: ContainerAppItem? = forceCloneInstall ? nil : (overwriteTargetApp ?? {
                    let sameBundleApps = currentInstalledApps.filter { $0.bundleId.lowercased() == rawBundleId.lowercased() }
                    if let mainApp = sameBundleApps.first(where: { $0.folderName.lowercased() == defaultCandidateFolder.lowercased() }) {
                        return mainApp
                    }
                    if let firstSameBundle = sameBundleApps.first {
                        return firstSameBundle
                    }
                    if let sameFolderApp = currentInstalledApps.first(where: {
                        $0.folderName.lowercased() == defaultCandidateFolder.lowercased() ||
                        $0.name.lowercased() == appName.lowercased()
                    }) {
                        return sameFolderApp
                    }
                    return nil
                }())

                let bundleFolderName: String
                let appDestination: URL
                let finalDisplayName: String
                let folderUUID: String
                var preservedLCInfo: [String: Any]? = nil

                if let targetApp = resolvedOverwriteTarget {
                    isOverwritingExisting = true
                    bundleFolderName = targetApp.folderName
                    appDestination = targetAppsDir.appendingPathComponent(bundleFolderName, isDirectory: true)
                    finalDisplayName = cleanedOverrideName.isEmpty ? targetApp.name : appName
                    folderUUID = targetApp.dataUUID

                    // 若目标应用正在多任务中运行，先结束其全部子进程释放文件句柄后再覆盖
                    await MainActor.run {
                        for running in GnoixMultitaskManager.shared.allSessions(forFolderName: targetApp.folderName) {
                            GnoixMultitaskManager.shared.terminateSession(running.id)
                        }
                    }

                    preservedLCInfo = GnoixContainerService.shared.readAppInfo(folderName: bundleFolderName)

                    if fm.fileExists(atPath: appDestination.path) {
                        let backup = fm.temporaryDirectory.appendingPathComponent("ContainerBackup_\(UUID().uuidString).app")
                        try? fm.removeItem(at: backup)
                        try fm.moveItem(at: appDestination, to: backup)
                        backupAppURL = backup
                    }
                } else if forceCloneInstall {
                    var idx = 2
                    var candidateFolder = "\(baseFolder) \(idx).app"
                    while fm.fileExists(atPath: targetAppsDir.appendingPathComponent(candidateFolder, isDirectory: true).path) {
                        idx += 1
                        candidateFolder = "\(baseFolder) \(idx).app"
                    }
                    bundleFolderName = candidateFolder
                    appDestination = targetAppsDir.appendingPathComponent(bundleFolderName, isDirectory: true)
                    finalDisplayName = cleanedOverrideName.isEmpty ? "\(appName) \(idx)" : cleanedOverrideName
                    folderUUID = UUID().uuidString
                } else {
                    let candidateDest = targetAppsDir.appendingPathComponent(defaultCandidateFolder, isDirectory: true)
                    bundleFolderName = defaultCandidateFolder
                    appDestination = candidateDest
                    finalDisplayName = appName

                    // 若磁盘上已存在同名 .app 目录，同样执行原位覆盖并继承其 LCDataUUID，防止产生 _1 分身
                    if fm.fileExists(atPath: candidateDest.path) {
                        isOverwritingExisting = true
                        var existingUUID: String? = nil
                        if let oldDict = GnoixContainerService.shared.readAppInfo(folderName: candidateDest.lastPathComponent) {
                            preservedLCInfo = oldDict
                            existingUUID = (oldDict["LCDataUUID"] as? String) ?? (oldDict[UDKey.Container.selectedContainer] as? String)
                        }
                        folderUUID = (existingUUID?.isEmpty == false) ? existingUUID! : UUID().uuidString

                        let backup = fm.temporaryDirectory.appendingPathComponent("ContainerBackup_\(UUID().uuidString).app")
                        try? fm.removeItem(at: backup)
                        try fm.moveItem(at: candidateDest, to: backup)
                        backupAppURL = backup
                    } else {
                        let preserved = Self.findPreservedDataContainers(
                            forBundleId: rawBundleId,
                            inDataDirectory: targetDataDir,
                            excludingReferencedAppsIn: targetAppsDir,
                            fileManager: fm
                        )
                        if !preserved.isEmpty {
                            reusedPreservedData = true
                            folderUUID = preserved[0].uuid
                            let baseTimestamp = Date().timeIntervalSince1970
                            let gnoixContainers: [[String: Any]] = preserved.enumerated().map { idx, item in
                                [
                                    "uuid": item.uuid,
                                    "name": item.name,
                                    "createdAt": item.preservedAt > 0 ? item.preservedAt : (baseTimestamp - Double(preserved.count - idx))
                                ]
                            }
                            let lcContainers: [[String: Any]] = preserved.enumerated().map { idx, item in
                                [
                                    "folderName": item.uuid,
                                    "name": (idx == 0 && item.name == "默认容器") ? "Default" : item.name
                                ]
                            }
                            preservedLCInfo = [
                                "GnoixDataContainers": gnoixContainers,
                                "LCContainers": lcContainers
                            ]
                        } else {
                            folderUUID = UUID().uuidString
                        }
                    }
                }

                try fm.moveItem(at: appFolder, to: appDestination)
                destinationAppURL = appDestination

                // #26：容器安装前修改的应用名称必须同时写入客态 Info.plist 与本地化
                // InfoPlist.strings（后者优先级更高），否则列表仍会显示 IPA 的原名。
                // 只覆盖名称，不改 Bundle ID 与可执行文件名。
                if !cleanedOverrideName.isEmpty {
                    AppBundleDisplayName.applyOverride(cleanedOverrideName, toAppBundle: appDestination, fileManager: fm)
                }

                // 应用安装前自定义配置（图标 / 版本 / 文件共享 / 机型限制 / 最低系统版本 / Watch 瘦身 / 插件拷贝）
                if let settings = installSettings {
                    let customLogs = AppBundleCustomizer.applyInfoPlistAndCleanup(settings, toAppBundle: appDestination, fileManager: fm)
                    for line in customLogs {
                        GnoixWriteContainerBootLog("🎨 安装设置: \(line)")
                    }
                    if settings.sandboxStripPlugIns {
                        let plugInsToStrip = appDestination.appendingPathComponent("PlugIns")
                        if fm.fileExists(atPath: plugInsToStrip.path) {
                            try? fm.removeItem(at: plugInsToStrip)
                            GnoixWriteContainerBootLog("🧹 安装设置: 已按用户选择移除 PlugIns 扩展")
                        }
                    }
                    let tweakRes = AppBundleCustomizer.stageTweaksForSandbox(settings, intoAppBundle: appDestination, fileManager: fm)
                    if !tweakRes.copiedDylibs.isEmpty {
                        GnoixWriteContainerBootLog("🧩 安装设置: 已注入 \(tweakRes.copiedDylibs.count) 个插件到 Tweaks/ (\(tweakRes.copiedDylibs.joined(separator: ", ")))")
                    }
                    for warn in tweakRes.warnings {
                        installWarnings.append(warn)
                    }
                }

                let destExecutableURL = appDestination.appendingPathComponent(executableName)

                // 3. 执行 LiveContainer 核心转换：修改 Mach-O 头从 MH_EXECUTE -> MH_DYLIB
                await MainActor.run {
                    self?.progressText = "正在进行 Mach-O 动态库化与指令集适配..."
                    self?.progressValue = 0.65
                }

                LCMachOHelper.fixupAppBundleSlices(destinationAppURL!)

                do {
                    try LCMachOHelper.patchExecutable(forContainer: destExecutableURL.path)
                } catch {
                    return (false, "Mach-O 动态库化转换失败: \(error.localizedDescription)")
                }

                // 4. 清理旧签名；PlugIns 改为逐个 appex 处理（对齐上游 patchGuestExtensions）：
                //    每个扩展的可执行文件单独走预检 + patchExecutable 动态库化，成功的保留
                //    (后续整包签名会一并覆盖 PlugIns 内的 Mach-O)，失败的只剔除该扩展并警告。
                //    注：fixupAppBundleSlices 是 vendored 核心的整包原语，无法确认其对 appex 子束的安全性，
                //    故 appex 只走路径级的 patchExecutable，不单独调用 fixup。
                let codeSig = destinationAppURL!.appendingPathComponent("_CodeSignature")
                try? fm.removeItem(at: codeSig)
                let plugIns = destinationAppURL!.appendingPathComponent("PlugIns")
                if fm.fileExists(atPath: plugIns.path) {
                    let appexURLs = (try? fm.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil))?.filter { $0.pathExtension.lowercased() == "appex" } ?? []
                    for appexURL in appexURLs {
                        var keepAppex = false
                        var appexSegCountMismatch = false
                        let appexInfoURL = appexURL.appendingPathComponent("Info.plist")
                        if let aData = try? Data(contentsOf: appexInfoURL),
                           let aPlist = (try? PropertyListSerialization.propertyList(from: aData, options: [], format: nil)) as? [String: Any],
                           let aExecName = aPlist["CFBundleExecutable"] as? String {
                            let aExecURL = appexURL.appendingPathComponent(aExecName)
                            if fm.fileExists(atPath: aExecURL.path),
                               LCMachOHelper.containerPreflightStatus(forExecutable: aExecURL.path) == .OK {
                                keepAppex = (try? LCMachOHelper.patchExecutable(forContainer: aExecURL.path)) != nil
                                if keepAppex {
                                    appexSegCountMismatch = LCMachOHelper.hasChainedFixupsSegmentCountMismatch(aExecURL.path)
                                }
                            }
                        }
                        if keepAppex {
                            // 对齐官方 LC patchGuestExtensions：为每个保留扩展写入独立 LCAppExtension.plist，
                            // iOS 27 上 LCRunGuestExtension 依赖该文件决定是否绕过 linkedit 校验。
                            let extMeta: [String: Any] = [
                                "segCountMismatch": appexSegCountMismatch
                            ]
                            if let metaData = try? PropertyListSerialization.data(fromPropertyList: extMeta, format: .binary, options: 0) {
                                try? metaData.write(to: appexURL.appendingPathComponent("LCAppExtension.plist"), options: .atomic)
                            }
                            NSLog("[GnoixContainer] 🧩 已保留并完成扩展动态库化: %@", appexURL.lastPathComponent)
                        } else {
                            try? fm.removeItem(at: appexURL)
                            NSLog("[GnoixContainer] ⚠️ 扩展 %@ 无法动态库化（加密 / 无 arm64 / 结构异常），已单独剔除，主应用继续安装", appexURL.lastPathComponent)
                            installWarnings.append("扩展 \(appexURL.lastPathComponent) 与沙盒不兼容，已跳过该扩展（主应用不受影响）")
                        }
                    }
                }

                // 5. 本地实时代码重签
                await MainActor.run {
                    self?.progressText = "正在使用端内内核写入动态运行代码签名..."
                    self?.progressValue = 0.80
                }

                let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
                do {
                    try ZSignBridge.signContainerMachOFiles(
                        destinationAppURL!.path,
                        p12Data: p12Data,
                        password: p12Password,
                        provisionPath: provisionPath,
                        bundleId: hostBundleId
                    )
                    let signatureTag = self?.generateContainerSignatureTag(p12Data: p12Data, provisionPath: provisionPath) ?? "\(hostBundleId)|zsign-v9"
                    try? signatureTag.data(using: .utf8)?.write(to: destinationAppURL!.appendingPathComponent(".gnoix_signed_tag"))
                } catch {
                    // 装签解耦（对齐上游 LiveContainer 的"签名失败保留应用"策略）：签名失败不再回滚删除应用。
                    // 应用照常完成安装并在 LCAppInfo 中标记 GnoixPendingSign，启动路径会据此先补签再启动，
                    // 补签成功后清除标记；无证书 (ZSign code 1) 同样走此路径，不再等于"所有 IPA 都装不上"。
                    pendingSign = true
                    installWarnings.append("签名尚未完成（\(error.localizedDescription)），将在首次启动时自动补签；如启动失败，请先同步或导入证书")
                    GnoixWriteContainerBootLog("⚠️ 容器安装签名未完成（应用已保留，待启动补签）app=\(bundleFolderName): \(error.localizedDescription)")
                    NSLog("[GnoixContainer] ⚠️ 安装签名未完成，应用保留待补签: %@ (%@)", bundleFolderName, error.localizedDescription)
                    try? fm.removeItem(at: destinationAppURL!.appendingPathComponent(".gnoix_signed_tag"))
                }

                // 6. 写入 LCAppInfo.plist 配置
                await MainActor.run {
                    self?.progressText = "正在生成沙盒数据隔离环境..."
                    self?.progressValue = 0.92
                }

                var lcAppInfo: [String: Any] = preservedLCInfo ?? [:]
                lcAppInfo["LCOrignalBundleIdentifier"] = rawBundleId
                lcAppInfo["LCDataUUID"] = folderUUID
                lcAppInfo["LCPatchRevision"] = 7
                lcAppInfo["bundlePath"] = bundleFolderName
                lcAppInfo["isSharedApp"] = false
                // 待签名标记：本次安装签名未完成时写入；启动路径据此 (连同签名标签不匹配) 先补签，补签成功后清除
                if pendingSign {
                    lcAppInfo["GnoixPendingSign"] = true
                } else {
                    lcAppInfo.removeValue(forKey: "GnoixPendingSign")
                }
                Self.preserveOrDefaultCompatFlags(in: &lcAppInfo, executablePath: destExecutableURL.path)
                lcAppInfo["segCountMismatch"] = LCMachOHelper.hasChainedFixupsSegmentCountMismatch(destExecutableURL.path)
                if lcAppInfo["LCContainers"] == nil {
                    lcAppInfo["LCContainers"] = [
                        [
                            "folderName": folderUUID,
                            "name": "Default"
                        ]
                    ]
                }

                if let settings = installSettings {
                    if settings.sandboxEnableJIT {
                        lcAppInfo["isJITNeeded"] = true
                        lcAppInfo["isJITEnabled"] = true
                    }
                    if !settings.selectedSharedTweakFileNames.isEmpty {
                        let validSharedPaths = settings.selectedSharedTweakFileNames.sorted().compactMap { name -> String? in
                            let path = sharedTweaksDir.appendingPathComponent(name).path
                            return fm.fileExists(atPath: path) ? path : nil
                        }
                        if !validSharedPaths.isEmpty {
                            let existingShared = (lcAppInfo[UDKey.Container.sharedTweaks] as? [String]) ?? []
                            let merged = Array(Set(existingShared + validSharedPaths)).sorted()
                            lcAppInfo[UDKey.Container.sharedTweaks] = merged
                        }
                    }
                    if settings.sandboxLaunchMode != .globalDefault {
                        let targetMode: ContainerAppLaunchMode = (settings.sandboxLaunchMode == .classic) ? .classic : .multitask
                        let folder = bundleFolderName
                        await MainActor.run {
                            self?.appLaunchModes[folder] = targetMode.rawValue
                            UserDefaults.standard.set(self?.appLaunchModes ?? [:], forKey: Self.appLaunchModesKey)
                        }
                    }
                }

                guard GnoixContainerService.shared.writeAppInfo(folderName: bundleFolderName, info: lcAppInfo),
                      (GnoixContainerService.shared.readAppInfo(folderName: bundleFolderName)?["LCDataUUID"] as? String) == folderUUID else {
                    throw NSError(domain: "GnoixContainer", code: 2, userInfo: [NSLocalizedDescriptionKey: "安装元数据写入后校验不一致"])
                }

                // 7. 初始化沙盒隔离目录，并确认元数据与实际目录一致。
                destinationDataURL = try Self.createContainerDataDirectory(uuid: folderUUID, bundleId: rawBundleId, baseDirectory: targetDataDir, fileManager: fm)

                installCompleted = true
                Self.invalidateIconCache(for: appDestination)

                let warningSuffix = installWarnings.isEmpty ? "" : "\n\n⚠️ 注意事项：\n• " + installWarnings.joined(separator: "\n• ")
                if isOverwritingExisting {
                    NSLog("[GnoixContainer] ✅ 沙盒覆盖升级完成: %@ (dataUUID=%@)", finalDisplayName, folderUUID)
                    GnoixWriteContainerBootLog("✅ 沙盒覆盖升级完成: app=\(bundleFolderName), dataUUID=\(folderUUID)")
                    return (true, "🎉 《\(finalDisplayName)》已成功覆盖升级，并沿用原沙盒数据目录。请启动应用确认存档和聊天记录正常。\(warningSuffix)")
                }
                if reusedPreservedData {
                    NSLog("[GnoixContainer] ✅ 沙盒重装完成并自动继承保留数据: %@ (dataUUID=%@)", finalDisplayName, folderUUID)
                    GnoixWriteContainerBootLog("✅ 沙盒重装并继承保留数据: app=\(bundleFolderName), dataUUID=\(folderUUID)")
                    return (true, "🎉 《\(finalDisplayName)》已重新安装，并自动继承此前保留的沙盒数据！随时可直接运行。\(warningSuffix)")
                }
                NSLog("[GnoixContainer] ✅ 沙盒安装完成: %@ (dataUUID=%@)", finalDisplayName, folderUUID)
                GnoixWriteContainerBootLog("✅ 沙盒安装完成: app=\(bundleFolderName), dataUUID=\(folderUUID)")
                return (true, "🎉 《\(finalDisplayName)》已成功安装到沙盒！随时可直接运行。\(warningSuffix)")
            } catch {
                NSLog("[GnoixContainer] ❌ 容器安装失败 (%@): %@", ipaURL.lastPathComponent, error.localizedDescription)
                GnoixWriteContainerBootLog("❌ 容器安装失败 (\(ipaURL.lastPathComponent)): \(error.localizedDescription)")
                return (false, "容器安装失败: \(error.localizedDescription)")
            }
        }.value

        scanInstalledApps()
        isProcessing = false
        progressValue = 1.0
        return result
    }

    /// 一键克隆已安装的容器应用为独立沙盒多开分身（无需重新选取 IPA）
    public func cloneInstalledApp(_ app: ContainerAppItem) async -> (success: Bool, message: String) {
        let fm = FileManager.default
        let sourceAppURL = applicationsDirectory.appendingPathComponent(app.folderName, isDirectory: true)
        guard fm.fileExists(atPath: sourceAppURL.path) else {
            return (false, "未找到源应用目录: \(app.folderName)")
        }

        isProcessing = true
        progressText = "正在为《\(app.name)》创建独立多开分身..."
        progressValue = 0.3
        defer {
            isProcessing = false
            progressValue = 1.0
        }

        let targetAppsDir = applicationsDirectory
        let targetDataDir = dataDirectory

        let result: (Bool, String) = await Task.detached(priority: .userInitiated) { () -> (Bool, String) in
            let fm = FileManager.default
            let baseRawName = app.name.replacingOccurrences(of: #"\s+\d+$"#, with: "", options: .regularExpression)
            let cleanBase = baseRawName
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let baseFolder = cleanBase.isEmpty ? "App" : cleanBase

            var cloneIndex = 2
            var candidateFolder = "\(baseFolder)_\(cloneIndex).app"
            var candidateDest = targetAppsDir.appendingPathComponent(candidateFolder, isDirectory: true)
            while fm.fileExists(atPath: candidateDest.path) {
                cloneIndex += 1
                candidateFolder = "\(baseFolder)_\(cloneIndex).app"
                candidateDest = targetAppsDir.appendingPathComponent(candidateFolder, isDirectory: true)
            }

            let cloneDisplayName = "\(baseRawName) \(cloneIndex)"
            let newUUID = UUID().uuidString

            do {
                try fm.copyItem(at: sourceAppURL, to: candidateDest)

                // 更新分身显示名称
                let infoPlistURL = candidateDest.appendingPathComponent("Info.plist")
                if let infoData = try? Data(contentsOf: infoPlistURL),
                   var plist = (try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)) as? [String: Any] {
                    plist["CFBundleDisplayName"] = cloneDisplayName
                    if let newData = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                        try? newData.write(to: infoPlistURL, options: .atomic)
                    }
                }

                // 为分身分配全新独立的 LCDataUUID 隔离沙盒
                var lcDict = GnoixContainerService.shared.readAppInfo(folderName: candidateFolder) ?? [:]
                lcDict["LCDataUUID"] = newUUID
                lcDict[UDKey.Container.selectedContainer] = newUUID
                lcDict["bundlePath"] = candidateFolder
                lcDict["LCContainers"] = [["folderName": newUUID, "name": "Default"]]
                // 独立分身与数据容器正交：不继承源应用的数据容器清单
                lcDict["GnoixDataContainers"] = [["uuid": newUUID, "name": "默认容器", "createdAt": Date().timeIntervalSince1970]]

                guard GnoixContainerService.shared.writeAppInfo(folderName: candidateFolder, info: lcDict) else {
                    throw NSError(domain: "GnoixContainer", code: 3, userInfo: [NSLocalizedDescriptionKey: "多开分身元数据写入失败"])
                }

                _ = try Self.createContainerDataDirectory(uuid: newUUID, bundleId: app.bundleId, baseDirectory: targetDataDir, fileManager: fm)
                return (true, "🎉 已成功创建独立多开分身《\(cloneDisplayName)》！拥有完全独立的账号与沙盒空间。")
            } catch {
                try? fm.removeItem(at: candidateDest)
                return (false, "创建多开分身失败: \(error.localizedDescription)")
            }
        }.value

        scanInstalledApps()
        return result
    }

    // MARK: - 将沙盒应用打包导出为标准 IPA 安装包
    public func exportAppAsIPA(app: ContainerAppItem) async throws -> URL {
        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let tempDir = fm.temporaryDirectory.appendingPathComponent("export_container_\(UUID().uuidString)")
            let payloadDir = tempDir.appendingPathComponent("Payload")
            try fm.createDirectory(at: payloadDir, withIntermediateDirectories: true)

            let appSourceURL = app.appURL
            guard fm.fileExists(atPath: appSourceURL.path) else {
                throw NSError(domain: "GnoixContainer", code: 404, userInfo: [NSLocalizedDescriptionKey: "沙盒应用目录不存在: \(appSourceURL.path)"])
            }

            let destAppURL = payloadDir.appendingPathComponent(appSourceURL.lastPathComponent)
            try fm.copyItem(at: appSourceURL, to: destAppURL)

            // 1. 清除旧的内嵌签名和描述文件，留给签名器重新签署
            try? fm.removeItem(at: destAppURL.appendingPathComponent("_CodeSignature"))
            try? fm.removeItem(at: destAppURL.appendingPathComponent("embedded.mobileprovision"))

            // 2. 清理指向宿主 Gnoix 或外部绝对路径的宿主专属软链接 (如 TweakLoader.dylib / CydiaSubstrate.framework)
            if let enumerator = fm.enumerator(at: destAppURL, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles]) {
                var symlinksToRemove: [URL] = []
                while let fileURL = enumerator.nextObject() as? URL {
                    if let res = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey]), res.isSymbolicLink == true {
                        if let destPath = try? fm.destinationOfSymbolicLink(atPath: fileURL.path) {
                            if destPath.contains("Gnoix.app") || destPath.hasPrefix("/private/var") || destPath.hasPrefix("/var/") {
                                symlinksToRemove.append(fileURL)
                            }
                        }
                    }
                }
                for linkURL in symlinksToRemove {
                    try? fm.removeItem(at: linkURL)
                    NSLog("[GnoixContainer] 清理导出 App 中的宿主外部符号链接: %@", linkURL.lastPathComponent)
                }
            }

            // 3. 检查并还原主可执行文件为原生 MH_EXECUTE 独立启动结构 (消除 MH_DYLIB 与 __PAGEZERO 偏移)
            if let infoPlistData = try? Data(contentsOf: destAppURL.appendingPathComponent("Info.plist")),
               let infoPlist = try? PropertyListSerialization.propertyList(from: infoPlistData, options: [], format: nil) as? [String: Any],
               let execName = infoPlist["CFBundleExecutable"] as? String {
                let execURL = destAppURL.appendingPathComponent(execName)
                if fm.fileExists(atPath: execURL.path) {
                    do {
                        try LCMachOHelper.restoreExecutable(forNativeLaunch: execURL.path)
                        NSLog("[GnoixContainer] ✅ 成功将《%@》主二进制还原为原生 MH_EXECUTE 独立启动结构", execName)
                    } catch {
                        NSLog("[GnoixContainer] ⚠️ 还原二进制 MH_EXECUTE 失败: %@", error.localizedDescription)
                    }
                }
            }

            let safeName = app.name.replacingOccurrences(of: " ", with: "_").filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            let cleanName = safeName.isEmpty ? "ContainerApp" : safeName
            let outputIPAURL = fm.temporaryDirectory.appendingPathComponent("\(cleanName)_\(UUID().uuidString.prefix(6)).ipa")

            try fm.zipItem(at: tempDir, to: outputIPAURL, shouldKeepParent: false)
            try? fm.removeItem(at: tempDir)

            NSLog("[GnoixContainer] 成功将沙盒应用打包为标准 IPA: %@", outputIPAURL.path)
            return outputIPAURL
        }.value
    }

    // MARK: - 启动容器应用

    public func repairContainerDataDirectory(for app: ContainerAppItem) {
        do {
            _ = try Self.createContainerDataDirectory(uuid: app.dataUUID, bundleId: app.bundleId, baseDirectory: dataDirectory)
            scanInstalledApps()
            alertMessage = "容器数据目录已检查并修复。"
        } catch {
            alertMessage = "修复失败：\(error.localizedDescription)\n\n为保护现有数据，没有删除或覆盖冲突文件。"
            NSLog("[GnoixContainer] 容器 %@ 数据目录修复失败: %@", app.folderName, error.localizedDescription)
        }
        showingAlert = true
    }

    private func reportLaunchValidationFailure(_ reason: String, appPath: String) {
        launchingAppId = nil
        alertMessage = "容器启动校验失败：\(reason)"
        showingAlert = true
        NSLog("[GnoixContainer] 启动前校验失败: reason=%@ path=%@", reason, appPath)
    }

    // MARK: - 外部快捷方式 / WebClip / URL Scheme 唤醒入口

    /// 是否属于宿主级路由（桌面快捷方式 / WebClip / 系统分享）。
    /// 这类 URL 必须由 Gnoix 自己消费，即使有沙盒应用正在运行也不能转交给客态。
    public static func isHostOnlyURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "livecontainer" || scheme == "gnoix" || scheme == "cn.oily.gnoix" else { return false }
        let host = url.host?.lowercased() ?? ""
        return ["launch-container", "launch", "livecontainer-launch", "open-url", "openurl", "share"].contains(host)
    }

    @discardableResult
    public func handleLaunchURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""

        // 匹配 livecontainer:// 或 gnoix:// 外部路由
        guard scheme == "livecontainer" || scheme == "gnoix" || scheme == "cn.oily.gnoix" else { return false }

        // 优先使用标准 URLComponents 解析 queryItems；若因未转义空格导致 components 为 nil，降级使用原生字符串解析
        let queryItems: [String: String] = {
            if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
                return items.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value }
            }
            // 兼容性降级解析（直接处理包含未编码空格或 '+' 的原始 URL）
            let rawQuery = url.absoluteString.components(separatedBy: "?").dropFirst().joined(separator: "?")
            guard !rawQuery.isEmpty else { return [:] }
            var dict: [String: String] = [:]
            for pair in rawQuery.components(separatedBy: "&") {
                let kv = pair.components(separatedBy: "=")
                if kv.count >= 2 {
                    let key = kv[0].lowercased().trimmingCharacters(in: .whitespaces)
                    let val = kv.dropFirst().joined(separator: "=").removingPercentEncoding ?? kv.dropFirst().joined(separator: "=")
                    dict[key] = val.replacingOccurrences(of: "+", with: " ").trimmingCharacters(in: .whitespaces)
                }
            }
            return dict
        }()

        // 🌟 1. 对齐 LiveContainer：处理 gnoix://open-url?url=<base64或编码URL>[&app=<名称>]
        if host == "open-url" || host == "openurl" || host == "share" {
            guard let rawURLParam = queryItems["url"] ?? queryItems["target"],
                  !rawURLParam.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            let preferredApp = queryItems["app"] ?? queryItems["folder-name"] ?? queryItems["bundle-id"]
            handleOpenExternalURL(rawURLParam, preferredAppName: preferredApp)
            return true
        }

        guard host == "livecontainer-launch" || host == "launch" || host == "launch-container" else { return false }

        // 扩展已直接投递到宿主时转存文件书签并清理可能残留的冷启动请求，避免下次冷启动误消费陈旧请求
        GnoixShareBridge.persistPendingFileBookmark()
        GnoixShareBridge.clearLaunchRequests()

        guard let rawTargetName = (queryItems["folder-name"] ?? queryItems["folder"] ?? queryItems["bundle-name"] ?? queryItems["bundle-id"] ?? queryItems["container-folder-name"] ?? queryItems["bundle_name"] ?? queryItems["name"])?.removingPercentEncoding,
              !rawTargetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }

        let targetFolderName = rawTargetName.replacingOccurrences(of: "+", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        NSLog("[GnoixContainer] 外部 URL 触发快速启动应用: %@", targetFolderName)

        Task { @MainActor in
            if self.installedApps.isEmpty {
                self.scanInstalledApps()
            }

            // 兼容 LC ShareExtension / 客态互跳：livecontainer-launch 可携带 open-url（base64）
            var decodedOpenURL: String? = nil
            if let rawOpen = queryItems["open-url"], !rawOpen.isEmpty {
                if let data = Data(base64Encoded: rawOpen),
                   let decoded = String(data: data, encoding: .utf8),
                   !decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    decodedOpenURL = decoded
                } else if let decoded = self.decodeSharedURLParameter(rawOpen) as String?,
                          !decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          decoded.contains("://") {
                    decodedOpenURL = decoded
                }
            }

            let findApp = { (target: String) -> ContainerAppItem? in
                let clean = target.trimmingCharacters(in: .whitespacesAndNewlines)
                let noApp = clean.hasSuffix(".app") ? String(clean.dropLast(4)) : clean

                // 1. 精确匹配
                if let matched = self.installedApps.first(where: {
                    $0.folderName.caseInsensitiveCompare(clean) == .orderedSame ||
                    $0.folderName.caseInsensitiveCompare("\(clean).app") == .orderedSame ||
                    $0.bundleId.caseInsensitiveCompare(clean) == .orderedSame ||
                    $0.name.caseInsensitiveCompare(clean) == .orderedSame ||
                    $0.name.caseInsensitiveCompare(noApp) == .orderedSame ||
                    $0.folderName.replacingOccurrences(of: ".app", with: "").caseInsensitiveCompare(noApp) == .orderedSame
                }) {
                    return matched
                }

                // 2. 智能容错模糊/前缀匹配 (例如 URL 因未编码空格被截断为 "Pure"，自动匹配 "Pure Bili" / "Pure Tube")
                if let prefixMatched = self.installedApps.first(where: {
                    $0.name.lowercased().hasPrefix(clean.lowercased()) ||
                    $0.folderName.lowercased().hasPrefix(clean.lowercased())
                }) {
                    NSLog("[GnoixContainer] 自动容错匹配到应用: %@ (原始参数: %@)", prefixMatched.name, clean)
                    return prefixMatched
                }

                return nil
            }

            let performLaunch: (ContainerAppItem) -> Void = { targetApp in
                if let openURL = decodedOpenURL, !openURL.isEmpty {
                    NSLog("[GnoixContainer] 🔗 外部快速启动并转发链接: app=%@ url=%@", targetApp.name, openURL)
                    self.openURL(openURL, in: targetApp)
                } else {
                    self.launchApp(targetApp)
                }
            }
            if let targetApp = findApp(targetFolderName) {
                performLaunch(targetApp)
            } else {
                self.scanInstalledApps()
                if let targetApp = findApp(targetFolderName) {
                    performLaunch(targetApp)
                } else {
                    self.alertMessage = "未在沙盒容器中找到应用《\(targetFolderName)》，请确认该应用是否已被卸载。"
                    self.showingAlert = true
                }
            }
        }
        return true
    }

    /// 查找注册了指定 URL Scheme 的已安装沙盒应用（对齐 LiveContainer 客态间 URL 互跳）
    public func findInstalledApp(forURLScheme scheme: String) -> ContainerAppItem? {
        let lowerScheme = scheme.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowerScheme.isEmpty,
              lowerScheme != "http",
              lowerScheme != "https",
              lowerScheme != "gnoix",
              lowerScheme != "livecontainer",
              lowerScheme != "cn.oily.gnoix" else { return nil }

        if installedApps.isEmpty {
            scanInstalledApps()
        }

        for app in installedApps {
            let plistURL = app.appURL.appendingPathComponent("Info.plist")
            guard let data = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let urlTypes = plist["CFBundleURLTypes"] as? [[String: Any]] else { continue }
            for entry in urlTypes {
                if let schemes = entry["CFBundleURLSchemes"] as? [String],
                   schemes.contains(where: { $0.lowercased() == lowerScheme }) {
                    return app
                }
            }
        }
        return nil
    }

    /// 将发往某个已安装沙盒应用的 URL Scheme 路由到对应多任务客态（已运行则直接聚焦转发，未运行则拉起后转发）
    @discardableResult
    public func routeGuestURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme, let targetApp = findInstalledApp(forURLScheme: scheme) else {
            return false
        }
        openURL(url.absoluteString, in: targetApp)
        return true
    }

    /// 解码来自 Share Extension 或外部快捷方式的 open-url 参数（兼容明文 URL、URL 编码、Base64 与 Base64URL）
    private func decodeSharedURLParameter(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let percentDecoded = trimmed.removingPercentEncoding ?? trimmed
        if percentDecoded.contains("://") {
            return percentDecoded
        }
        var b64 = percentDecoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = b64.count % 4
        if remainder > 0 {
            b64 += String(repeating: "=", count: 4 - remainder)
        }
        if let data = Data(base64Encoded: b64),
           let decoded = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !decoded.isEmpty {
            return decoded
        }
        return percentDecoded
    }

    /// 根据常见网址域名智能推测最可能承接的容器应用（用于分享弹窗置顶推荐）
    private func smartRecommendedApp(for url: URL, in apps: [ContainerAppItem]) -> ContainerAppItem? {
        if let scheme = url.scheme?.lowercased(), scheme != "http", scheme != "https" {
            if let matched = findInstalledApp(forURLScheme: scheme) {
                return matched
            }
        }
        let host = (url.host ?? "").lowercased()
        guard !host.isEmpty else { return nil }
        let domainHints: [(domains: [String], keywords: [String], schemes: [String])] = [
            (["work.weixin.qq.com", "wework"], ["企业微信", "wecom", "wxwork"], ["wxwork"]),
            (["weixin.qq.com", "mp.weixin.qq.com"], ["微信", "wechat"], ["weixin", "wechat"]),
            (["bilibili.com", "b23.tv"], ["哔哩", "bili"], ["bilibili"]),
            (["xiaohongshu.com", "xhslink.com"], ["小红书", "red"], ["xhsdiscover"]),
            (["douyin.com", "iesdouyin.com"], ["抖音", "douyin"], ["snssdk1128", "aweme"]),
            (["t.me", "telegram.me", "telegram.org"], ["telegram", "tg", "swiftgram", "nicegram"], ["tg", "telegram"]),
            (["x.com", "twitter.com"], ["twitter", "x"], ["twitter"]),
            (["youtube.com", "youtu.be"], ["youtube", "tube"], ["youtube"]),
            (["zhihu.com"], ["知乎", "zhihu"], ["zhihu"]),
            (["weibo.com", "weibo.cn"], ["微博", "weibo"], ["sinaweibo"]),
            (["taobao.com", "tmall.com", "tb.cn"], ["淘宝", "天猫"], ["taobao", "tbopen"]),
            (["jd.com", "3.cn"], ["京东"], ["openapp.jdmobile"])
        ]
        for hint in domainHints {
            if hint.domains.contains(where: { host == $0 || host.hasSuffix(".\($0)") || host.contains($0) }) {
                for s in hint.schemes {
                    if let matched = findInstalledApp(forURLScheme: s) {
                        return matched
                    }
                }
                if let matched = apps.first(where: { app in
                    let haystack = "\(app.name) \(app.folderName) \(app.bundleId)".lowercased()
                    return hint.keywords.contains(where: { haystack.contains($0) })
                }) {
                    return matched
                }
            }
        }
        return nil
    }

    /// 处理外部通过 Share Extension 或 gnoix://open-url 传入的链接，自动匹配或弹出容器应用选择器
    public func handleOpenExternalURL(_ rawURLString: String, preferredAppName: String? = nil) {
        let resolvedString = decodeSharedURLParameter(rawURLString)
        guard let targetURL = URL(string: resolvedString) else {
            NSLog("[GnoixContainer] ⚠️ 无法解析外部共享链接: %@", resolvedString)
            return
        }
        NSLog("[GnoixContainer] 🌐 收到外部共享链接: %@", resolvedString)

        Task { @MainActor in
            if self.installedApps.isEmpty {
                self.scanInstalledApps()
            }
            guard !self.installedApps.isEmpty else {
                self.alertMessage = "当前沙盒容器尚未安装任何应用，请先导入 IPA。"
                self.showingAlert = true
                return
            }

            // 1. 明确指定了目标应用
            if let preferred = preferredAppName?.trimmingCharacters(in: .whitespacesAndNewlines), !preferred.isEmpty {
                if let matched = self.installedApps.first(where: {
                    $0.folderName.caseInsensitiveCompare(preferred) == .orderedSame ||
                    $0.bundleId.caseInsensitiveCompare(preferred) == .orderedSame ||
                    $0.name.caseInsensitiveCompare(preferred) == .orderedSame
                }) {
                    self.openURL(resolvedString, in: matched)
                    return
                }
            }

            // 2. 非 http/https 自定义 URL Scheme 精确命中某个容器应用，直接无缝拉起并转发
            if let scheme = targetURL.scheme?.lowercased(), scheme != "http", scheme != "https",
               let matched = self.findInstalledApp(forURLScheme: scheme) {
                self.openURL(resolvedString, in: matched)
                return
            }

            // 3. 网页链接 (https://...) 或多候选链接：弹出精致的容器应用选择面板，并将智能推荐置顶
            let recommended = self.smartRecommendedApp(for: targetURL, in: self.installedApps)
            self.presentOpenURLAppPicker(urlString: resolvedString, recommendedApp: recommended)
        }
    }

    /// 将指定 URL 投递给目标容器应用（多任务优先聚焦/拉起并转发；单开则写入待投递 URL 后冷启动注入）
    nonisolated private static func copySharedFileToGuestInbox(_ source: URL, appDataUUID: String, dataRoot: URL) -> URL? {
        let fm = FileManager.default
        let inbox = dataRoot
            .appendingPathComponent(appDataUUID, isDirectory: true)
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("Inbox", isDirectory: true)
        do {
            try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        } catch { return nil }
        var rawName = source.lastPathComponent
        if rawName.count > 9 {
            let prefix = rawName.prefix(8)
            let rest = rawName.dropFirst(8)
            if prefix.allSatisfy({ $0.isHexDigit }), rest.first == "-" {
                rawName = String(rest.dropFirst())
            }
        }
        let safeName = rawName.isEmpty ? "shared-file" : rawName
        let dest = inbox.appendingPathComponent(safeName)
        if source.standardizedFileURL.path == dest.standardizedFileURL.path { return dest }
        do {
            try? fm.removeItem(at: dest)
            try fm.copyItem(at: source, to: dest)
            return dest
        } catch {
            NSLog("[GnoixContainer] ⚠️ 分享文件拷贝至客态 Inbox 失败: %@", error.localizedDescription)
            return nil
        }
    }

    public func openURL(_ urlString: String, in targetApp: ContainerAppItem) {
        let originalURLString = urlString
        let hasAnyURL = !originalURLString.isEmpty
        NSLog("[GnoixContainer] 🔗 投递外部%@到沙盒应用《%@》: %@", hasAnyURL ? "链接/文件" : "启动请求", targetApp.name, originalURLString)
        Task { @MainActor in
            // 分享文件：先将文件复制到客态自己的 Documents/Inbox，确保多任务子进程沙盒内可直接读取
            var effectiveURLString = originalURLString
            if let src = URL(string: originalURLString), src.isFileURL {
                let dataRoot = self.dataDirectory
                let uuid = targetApp.dataUUID
                let staged = await Task.detached(priority: .userInitiated) {
                    Self.copySharedFileToGuestInbox(src, appDataUUID: uuid, dataRoot: dataRoot)
                }.value
                if let staged {
                    effectiveURLString = staged.absoluteString
                    NSLog("[GnoixContainer] 📎 分享文件已复制到客态 Inbox: %@", staged.path)
                } else {
                    NSLog("[GnoixContainer] ⚠️ 分享文件无法复制到客态 Inbox，沿用原路径: %@", src.path)
                }
            }
            let hasURL = !effectiveURLString.isEmpty
            let multitask = GnoixMultitaskManager.shared
            if let existing = multitask.activeSession(for: targetApp) {
                multitask.restoreAndFocus(sessionID: existing.id)
                if hasURL {
                    multitask.forwardURLScheme(effectiveURLString, to: existing.id)
                }
            } else if multitask.isMultitaskSupported && self.shouldUseMultitask(for: targetApp) {
                // 对齐 LC AppSceneViewController / LCAppModel.runApp：
                // 新会话启动前写入标准 defaults launchAppUrlScheme，由 SceneVC 作为 appInfo 传入 LiveProcess，
                // LCBootstrap 再设置为 lcLaunchURL，客态 scene 首次 connect 时由 GuestHooks 消费并下发文件 URL。
                if hasURL {
                    UserDefaults.standard.set(effectiveURLString, forKey: "launchAppUrlScheme")
                } else {
                    UserDefaults.standard.removeObject(forKey: "launchAppUrlScheme")
                }
                UserDefaults.standard.synchronize()
                self.launchAppInMultitask(targetApp)
            } else {
                UserDefaults.standard.removeObject(forKey: "launchAppUrlScheme")
                if hasURL {
                    UserDefaults.standard.set(effectiveURLString, forKey: UDKey.Container.pendingGuestOpenURL)
                } else {
                    UserDefaults.standard.removeObject(forKey: UDKey.Container.pendingGuestOpenURL)
                }
                UserDefaults.standard.synchronize()
                self.launchApp(targetApp)
            }
        }
    }

    /// 弹出原生底部选择面板，让用户一键选择用哪个容器应用打开外部共享链接
    private func presentOpenURLAppPicker(urlString: String, recommendedApp: ContainerAppItem?) {
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController
            ?? windowScene.windows.first?.rootViewController else {
            return
        }

        var topVC = rootVC
        while let presented = topVC.presentedViewController {
            topVC = presented
        }

        var orderedApps = installedApps
        if let rec = recommendedApp, let idx = orderedApps.firstIndex(where: { $0.id == rec.id }) {
            let item = orderedApps.remove(at: idx)
            orderedApps.insert(item, at: 0)
        }

        let pickerView = GnoixOpenURLAppPickerSheet(
            urlString: urlString,
            apps: orderedApps,
            recommendedAppID: recommendedApp?.id,
            onSelect: { [weak self, weak topVC] app in
                topVC?.dismiss(animated: true) {
                    self?.openURL(urlString, in: app)
                }
            },
            onCancel: { [weak topVC] in
                topVC?.dismiss(animated: true)
            }
        )

        let hosting = UIHostingController(rootView: pickerView)
        hosting.modalPresentationStyle = .pageSheet
        if let sheet = hosting.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            sheet.preferredCornerRadius = 24
        }
        topVC.present(hosting, animated: true)
    }

    public func shouldUseMultitask(for app: ContainerAppItem) -> Bool {
        guard GnoixMultitaskManager.shared.isMultitaskSupported else { return false }
        switch launchMode(for: app) {
        case .followGlobal:
            return GnoixMultitaskManager.shared.preferMultitaskLaunch
        case .multitask, .multitaskFullscreen:
            return true
        case .classic:
            return false
        }
    }

    /// 官方 LiveContainer 容器模块（内置 LCContainerModule）的启动桥接入口。
    /// 统一回到 Gnoix 现有签名 / 插件 / JIT / 多任务链路，避免两套启动逻辑分叉。
    public func launchAppFromLCModule(
        folderName: String,
        dataUUID: String?,
        multitask: Bool
    ) -> (success: Bool, errorMessage: String?) {
        guard hasJITLessCertificate else {
            return (
                false,
                "尚未检测到有效的免 JIT 开发者证书。请先在容器页顶部同步 Apple ID 免 JIT 证书，或导入与宿主匹配的 P12 证书后再启动。"
            )
        }

        func findTargetApp() -> ContainerAppItem? {
            let uuid = dataUUID ?? ""
            if !uuid.isEmpty,
               let exact = installedApps.first(where: { $0.folderName == folderName && $0.dataUUID == uuid }) {
                return exact
            }
            return installedApps.first(where: { $0.folderName == folderName })
                ?? installedApps.first(where: { !uuid.isEmpty && $0.dataUUID == uuid })
        }

        if installedApps.isEmpty {
            scanInstalledApps()
        }
        var targetApp = findTargetApp()
        if targetApp == nil {
            scanInstalledApps(force: true)
            targetApp = findTargetApp()
        }
        guard let app = targetApp else {
            return (false, "未在沙盒容器中找到应用《\(folderName)》，请确认应用是否已安装。")
        }

        let targetUUID = (dataUUID?.isEmpty == false) ? dataUUID! : app.dataUUID
        if multitask {
            if GnoixMultitaskManager.shared.isMultitaskSupported {
                GnoixMultitaskManager.shared.launchOrFocus(app: app, dataUUID: targetUUID)
            } else {
                // 当前安装包缺少多任务扩展时，平滑降级为经典单开，避免官方 LC 侧卡住。
                var classicApp = app
                if targetUUID != app.dataUUID {
                    ContainerDataProfileManager.shared.setActiveProfile(targetUUID, for: app)
                    classicApp = installedApps.first(where: { $0.folderName == app.folderName && $0.dataUUID == targetUUID })
                        ?? installedApps.first(where: { $0.folderName == app.folderName })
                        ?? app
                }
                launchApp(classicApp, forceClassic: true)
            }
        } else {
            var classicApp = app
            if targetUUID != app.dataUUID {
                ContainerDataProfileManager.shared.setActiveProfile(targetUUID, for: app)
                classicApp = installedApps.first(where: { $0.folderName == app.folderName && $0.dataUUID == targetUUID })
                    ?? installedApps.first(where: { $0.folderName == app.folderName })
                    ?? app
            }
            launchApp(classicApp, forceClassic: true)
        }
        return (true, nil)
    }

    public func launchApp(_ app: ContainerAppItem, withJIT: Bool? = nil, forceClassic: Bool = false) {
        let targetJIT = withJIT ?? app.isJITEnabled
        let mode = launchMode(for: app)
        let preferMultitaskForApp: Bool
        var explicitMaximized: Bool? = nil
        if forceClassic {
            preferMultitaskForApp = false
        } else {
            switch mode {
            case .followGlobal:
                preferMultitaskForApp = GnoixMultitaskManager.shared.preferMultitaskLaunch
                explicitMaximized = GnoixMultitaskManager.shared.defaultLaunchFullscreen
            case .multitask:
                preferMultitaskForApp = true
                explicitMaximized = false
            case .multitaskFullscreen:
                preferMultitaskForApp = true
                explicitMaximized = true
            case .classic:
                preferMultitaskForApp = false
            }
        }
        // 多任务与单启动模式下，TXM 硬件设备 (iOS 26+) 均优先使用 Gnoix 内置 TXM 调试器：
        // - 多任务：宿主主进程常驻响应子进程 brk #0xf00d / #0x68 / #0x69；
        // - 单启动：冷启动前通过 LiveProcess.appex（GnoixTXMHelperMode）附加回宿主 PID 常驻守护，免 StikDebug；
        // 仅当缺少配对文件或缺少 LiveProcess 扩展时回退至外部 StikDebug。
        let requiresTXMDebugger = ProcessInfo.processInfo.gnoixHasTXM
        let useMultitask = preferMultitaskForApp && GnoixMultitaskManager.shared.isMultitaskSupported
        let canUseBuiltInSingleOpenTXM = (AutoSignManager.shared.pairingFile != nil) && GnoixHeadlessWorkerHost.isSupported()

        // 多任务极速直通：若目标应用会话已在运行，点击瞬间直接切回前台，0 转圈 0 延迟
        if useMultitask, GnoixMultitaskManager.shared.activeSession(for: app) != nil {
            recordAppOpened(app)
            GnoixMultitaskManager.shared.launchOrFocus(app: app, dataUUID: app.dataUUID, overrideMaximized: explicitMaximized)
            return
        }

        guard inFlightLaunchAppId == nil else { return }
        inFlightLaunchAppId = app.id

        // 经典单开读 LCDataUUID：从容器入口启动时先切默认容器
        if !useMultitask {
            let diskUUID = GnoixContainerService.shared.readAppInfo(folderName: app.folderName)?["LCDataUUID"] as? String
            if let diskUUID, !diskUUID.isEmpty, diskUUID != app.dataUUID {
                ContainerDataProfileManager.shared.setActiveProfile(app.dataUUID, for: app)
            }
        }

        if targetJIT && !Self.isHostJITEnabled() && !useMultitask {
            if AutoSignManager.shared.pairingFile == nil || (requiresTXMDebugger && !canUseBuiltInSingleOpenTXM) {
                Task { @MainActor in
                    await self.launchAppWithExternalJIT(app, type: "stikjit")
                    self.inFlightLaunchAppId = nil
                }
                return
            }
        }
        Task { @MainActor in
            await self.launchAppInternal(app, withJIT: targetJIT, multitask: useMultitask, overrideMaximized: explicitMaximized)
            self.inFlightLaunchAppId = nil
        }
    }

    /// 强制以多任务浮窗/全屏模式启动沙盒应用（不重启宿主，可多开并发运行）
    public func launchAppInMultitask(_ app: ContainerAppItem, fullscreen: Bool? = nil) {
        guard GnoixMultitaskManager.shared.isMultitaskSupported else {
            self.launchingAppId = nil
            alertMessage = "当前安装包未包含 Gnoix Process（可能由于免费 Apple ID 配额限制被剥离）。请通过「经典单开」启动，或待配额充足后重新完整安装 Gnoix。"
            showingAlert = true
            return
        }
        if GnoixMultitaskManager.shared.activeSession(for: app) != nil {
            recordAppOpened(app)
            GnoixMultitaskManager.shared.launchOrFocus(app: app, dataUUID: app.dataUUID, overrideMaximized: fullscreen)
            return
        }
        guard inFlightLaunchAppId == nil else { return }
        inFlightLaunchAppId = app.id
        Task { @MainActor in
            await self.launchAppInternal(app, withJIT: app.isJITEnabled, multitask: true, overrideMaximized: fullscreen)
            self.inFlightLaunchAppId = nil
        }
    }

    /// 核心：使用内置 JIT 极速直达启动沙盒应用（TXM 设备复用 LiveProcess.appex 守护，免 StikDebug）
    public func launchAppWithInternalJIT(_ app: ContainerAppItem) async {
        let hasPairing = AutoSignManager.shared.pairingFile != nil
        let canUseBuiltIn = hasPairing && (!ProcessInfo.processInfo.gnoixHasTXM || GnoixHeadlessWorkerHost.isSupported())
        if canUseBuiltIn {
            await launchAppInternal(app, withJIT: true, multitask: false)
        } else {
            await launchAppWithExternalJIT(app, type: "stikjit")
        }
    }

    /// 核心：预设目标应用环境并唤起外部 JIT 激活器 (StikDebug/SideStore)
    /// 彻底解决“StikDebug 打开的是宿主而非容器、再次启动容器导致 JIT 丢失”的问题
    public func launchAppWithExternalJIT(_ app: ContainerAppItem, type: String = "stikjit") async {
        self.launchingAppId = app.id
        self.isProcessing = true
        self.progressText = "正在预设应用运行环境..."

        let fm = FileManager.default
        let appBundleURL = applicationsDirectory.appendingPathComponent(app.folderName, isDirectory: true)
        guard var lcInfo = GnoixContainerService.shared.readAppInfo(folderName: app.folderName),
              let diskUUID = lcInfo["LCDataUUID"] as? String, !diskUUID.isEmpty else {
            self.launchingAppId = nil
            self.isProcessing = false
            self.alertMessage = "应用环境校验失败，缺少 LCDataUUID"
            self.showingAlert = true
            return
        }

        _ = try? Self.createContainerDataDirectory(uuid: diskUUID, bundleId: app.bundleId, baseDirectory: dataDirectory, fileManager: fm)

        // 去自锁存：此处不得再把 isJITNeeded/isJITEnabled 强写为 true 落盘。
        // 这两个键是用户在详情页显式设置的默认 JIT 偏好（唯一合法写入口是 setJITEnabled），
        // 一次性外部 JIT 启动若在此落盘，偏好会被永久锁存为 JIT，此后每次普通启动都被送去 StikDebug。
        // 本次启动的 JIT 语义由下方 writeLaunchHandoff(needInternalJIT: false, ignoreJIT: false) 交接传递；
        // 客态 main.m 与 LC 核心均不读取 LCAppInfo 的这两个键（已全仓核查），移除强写不影响本次启动。
        // TweakLoader 的加载方式必须与二进制实际状态一致：
        // 已注入 LC_LOAD_DYLIB 时交给 dyld 早期加载，否则保留运行时兜底加载。
        let guestExecName = (NSDictionary(contentsOf: appBundleURL.appendingPathComponent("Info.plist"))?["CFBundleExecutable"] as? String)
            ?? app.folderName.replacingOccurrences(of: ".app", with: "")
        let guestExecPath = appBundleURL.appendingPathComponent(guestExecName).path
        if fm.fileExists(atPath: guestExecPath) {
            lcInfo["segCountMismatch"] = LCMachOHelper.hasChainedFixupsSegmentCountMismatch(guestExecPath)
            _ = Self.applyAutoSpoofSDKVersionIfNeeded(to: &lcInfo, executablePath: guestExecPath)
        }
        if (lcInfo["GnoixUserCustomCompat"] as? Bool) != true {
            lcInfo["doUseLCBundleId"] = false
        }
        // 安全模式（禁用插件注入）：仅认独立开关 GnoixUserSafeMode，避免被内部 dontInjectTweakLoader=true 误伤
        let userSafeMode = (lcInfo["GnoixUserSafeMode"] as? Bool) == true
        lcInfo["dontInjectTweakLoader"] = true
        lcInfo["dontLoadTweakLoader"] = userSafeMode

        let appTweaksDir = getTweaksDirectory(for: app)
        let enabledTweaks = getTweaks(for: app).filter { $0.isEnabled }
        let sharedPaths = enabledSharedTweakPaths(for: app)
        if !userSafeMode {
            if !enabledTweaks.isEmpty {
                lcInfo[UDKey.Container.tweakFolder] = appTweaksDir.path
                lcInfo["dontLoadTweakLoader"] = false
            } else {
                lcInfo.removeValue(forKey: UDKey.Container.tweakFolder)
            }
            if !sharedPaths.isEmpty {
                lcInfo[UDKey.Container.sharedTweaks] = sharedPaths
                lcInfo["dontLoadTweakLoader"] = false
            } else {
                lcInfo.removeValue(forKey: UDKey.Container.sharedTweaks)
            }
        } else {
            lcInfo["dontLoadTweakLoader"] = true
            lcInfo.removeValue(forKey: UDKey.Container.tweakFolder)
            lcInfo.removeValue(forKey: UDKey.Container.sharedTweaks)
        }

        _ = GnoixContainerService.shared.writeAppInfo(folderName: app.folderName, info: lcInfo)

        // 关键防护（修复导入备份后 JIT 启动报 dlopen code signature invalid）：
        // 即使通过外部 JIT 激活器启动，iOS 内核 AMFI 仍要求客态 Mach-O 与当前宿主同 Team 签名。
        // 若检测到二进制尚未规范化或签名标签与当前宿主不匹配，先执行切片签名再跳转 JIT 激活器。
        var wasPatchedForJIT = false
        if fm.fileExists(atPath: guestExecPath) && !LCMachOHelper.isMachOProperlyPatchedDylib(guestExecPath) {
            try? LCMachOHelper.patchExecutable(forContainer: guestExecPath)
            chmod(guestExecPath, 0o755)
            wasPatchedForJIT = true
        }
        if hasJITLessCertificate,
           let p12Data = UserDefaults.standard.data(forKey: UDKey.Container.certificateData),
           p12Data.count >= 500 {
            let provPath = getEffectiveContainerProvisionPath()
            let signTagURL = appBundleURL.appendingPathComponent(".gnoix_signed_tag")
            let expectedTag = generateContainerSignatureTag(p12Data: p12Data, provisionPath: provPath)
            let savedTag = (try? String(contentsOf: signTagURL, encoding: .utf8)) ?? ""
            let lastCombinedErr = "\(UserDefaults.standard.string(forKey: UDKey.Container.lastReportedError) ?? "") \(UserDefaults.standard.string(forKey: "error") ?? "")"
            let hadSignErr = lastCombinedErr.contains("code signature invalid") || lastCombinedErr.contains("errno=1")
            if wasPatchedForJIT || savedTag != expectedTag || hadSignErr {
                var certPassword = Self.loadJITLessCertificatePassword()
                if certPassword.isEmpty { certPassword = UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword) ?? "" }
                if ZSignBridge.verifyP12Data(p12Data, password: certPassword) {
                    self.progressText = "正在校准切片签名..."
                    let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.gnoix"
                    LCMachOHelper.fixupAppBundleSlices(appBundleURL)
                    if (try? ZSignBridge.signContainerMachOFiles(
                        appBundleURL.path,
                        p12Data: p12Data,
                        password: certPassword,
                        provisionPath: provPath,
                        bundleId: hostBundleId
                    )) != nil {
                        try? expectedTag.data(using: .utf8)?.write(to: signTagURL, options: .atomic)
                        // 补签成功：清除安装时写入的待签名标记
                        if (lcInfo["GnoixPendingSign"] as? Bool) == true {
                            lcInfo.removeValue(forKey: "GnoixPendingSign")
                            _ = GnoixContainerService.shared.writeAppInfo(folderName: app.folderName, info: lcInfo)
                        }
                        UserDefaults.standard.removeObject(forKey: "error")
                        UserDefaults.standard.removeObject(forKey: UDKey.Container.lastReportedError)
                        GnoixWriteContainerBootLog("🔏 [直达模式] 启动前已完成同源切片重签: \(app.folderName)")
                    }
                }
            }
        }

        // 预设启动标记至 UserDefaults 与 next_launch_container.plist (时效放宽为 120 秒，为外部 JIT 工具激活预留充足时间)
        let defaults = UserDefaults.standard
        let requestID = UUID().uuidString
        let launchTime = Date().timeIntervalSince1970
        defaults.set(false, forKey: UDKey.Container.autoTriggerStikDebug)
        // 外部 JIT 激活通道：需要 JIT，但不触发端内 JIT
        LCMachOHelper.writeLaunchHandoff(toHost: app.folderName,
                                         dataUUID: diskUUID,
                                         requestID: requestID,
                                         timestamp: launchTime,
                                         needInternalJIT: false,
                                         ignoreJIT: false)

        self.isProcessing = false
        self.progressText = ""

        GnoixWriteContainerBootLog("⚡️ [直达模式] 已预设直达容器应用 requestID=\(requestID), app=\(app.folderName), 即将调起 JIT 激活器直达启动...")

        // 调起 JIT 激活器，并在成功跳转后主动退出当前宿主进程
        Self.openJITEnabler(type: type) { success in
            if !success {
                self.alertMessage = "未检测到外部 JIT 调试器。\n\n您可以尝试以免 JIT 模式启动；如果启动失败，请先同步或导入与宿主匹配的开发证书，再根据启动错误排查应用兼容性。".localized
                self.showingAlert = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.launchingAppId = nil
                }
            } else {
                GnoixWriteContainerBootLog("⚡️ [直达模式] 已成功移交 StikDebug，0.35s 后退出当前宿主以便调试器冷启动进入目标应用")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    exit(0)
                }
            }
        }
    }

    private func launchAppInternal(_ app: ContainerAppItem, withJIT: Bool, multitask: Bool = false, overrideMaximized: Bool? = nil) async {
        let fm = FileManager.default
        guard !isProcessing else {
            self.launchingAppId = nil
            reportLaunchValidationFailure("正在执行其他容器操作，请稍后再试", appPath: app.folderName)
            return
        }

        // 1. 启动前确保免 JIT 开发者签名证书就绪（纯本地读取，绝不在启动时网络请求或重新申请证书）
        guard hasJITLessCertificate else {
            self.launchingAppId = nil
            alertMessage = "启动免 JIT 沙盒容器需要开发者证书：\n请在容器界面顶部点击【一键同步】或【导入 P12 证书】后即可直接启动！"
            showingAlert = true
            return
        }

        // 核心对齐 LiveContainer 官方规范：校验免 JIT 证书与签名指纹匹配度，避免明知指纹错配仍反复重启并触发 errno=1 闪退
        let diagnosis = diagnoseCertificate()
        if !diagnosis.isCertMatched {
            GnoixWriteContainerBootLog("ℹ️ 免 JIT 证书状态: \(diagnosis.summary)")
            if !withJIT {
                if let hTeam = diagnosis.hostTeamId, let pTeam = diagnosis.p12TeamId,
                   !hTeam.isEmpty, !pTeam.isEmpty, hTeam != pTeam {
                    self.launchingAppId = nil
                    alertMessage = "⚠️ Team ID 错配：宿主[\(hTeam)] 与 沙盒[\(pTeam)] 属于不同开发者账号，请先在【自动签名】中登录同一 Apple ID！"
                    showingAlert = true
                    isProcessing = false
                    return
                }
                if diagnosis.summary.contains("不同证书") || diagnosis.summary.contains("不同源") || diagnosis.summary.contains("私钥") || diagnosis.summary.contains("未导入") || diagnosis.summary.contains("缺失") {
                    self.launchingAppId = nil
                    alertMessage = "⚠️ 免 JIT 证书未对齐，继续启动会触发内核签名失效 (errno=1) 闪退：\n\(diagnosis.summary)\n\n请先前往【沙盒设置 -> 一键同步/导入同一 P12 证书】，或使用【JIT 直达启动】。"
                    showingAlert = true
                    isProcessing = false
                    return
                }
            }
            NSLog("[GnoixContainer] 🚀 当前诊断状态 (%@)，继续尝试容器启动", diagnosis.summary)
        }

        guard let p12Data = UserDefaults.standard.data(forKey: UDKey.Container.certificateData), p12Data.count >= 500 else {
            self.launchingAppId = nil
            alertMessage = "未找到有效的免 JIT 证书数据，请先导入或登录 Apple ID"
            showingAlert = true
            isProcessing = false
            return
        }

        let appBundleURL = applicationsDirectory.appendingPathComponent(app.folderName, isDirectory: true)
        let infoPlistURL = appBundleURL.appendingPathComponent("Info.plist")
        guard fm.fileExists(atPath: appBundleURL.path) else {
            reportLaunchValidationFailure("应用目录不存在", appPath: appBundleURL.path)
            return
        }

        // 提前判定签名缓存是否命中（极速通道）：已通过校验并签名的应用跳过全包 Mach-O 越狱依赖遍历，彻底消除主线程卡顿
        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        let provPath = getEffectiveContainerProvisionPath()
        let signTagURL = appBundleURL.appendingPathComponent(".gnoix_signed_tag")
        let signatureTag = generateContainerSignatureTag(p12Data: p12Data, provisionPath: provPath)
        let savedTag = (try? String(contentsOf: signTagURL, encoding: .utf8)) ?? ""
        let isTagExactMatch = (savedTag == signatureTag)

        let lastReportedErr = UserDefaults.standard.string(forKey: UDKey.Container.lastReportedError) ?? ""
        let lastStandardErr = UserDefaults.standard.string(forKey: "error") ?? ""
        let lastCombinedErr = "\(lastReportedErr) \(lastStandardErr)"
        let hadCrashLastError = lastCombinedErr.contains("code signature invalid")
            || lastCombinedErr.contains("errno=1")
            || lastCombinedErr.contains("Library not loaded")
            || lastCombinedErr.contains("missing LC_ID_DYLIB")
            || lastCombinedErr.contains("MH_DYLIB")

        let fastPathEligible = isTagExactMatch && !hadCrashLastError

        if !fastPathEligible {
            // 仅在首次启动或重签路径扫描 roothide / 越狱专属强依赖，日常极速启动 0 毫秒跳过
            // 与安装侧统一口径：越狱专属依赖不再硬拦截启动——依赖缺失是运行期问题，仅记录警告并继续尝试启动
            let unsupportedDeps = LCMachOHelper.unsupportedJailbreakDependencies(inBundle: appBundleURL.path)
            if !unsupportedDeps.isEmpty {
                GnoixWriteContainerBootLog("⚠️ 启动警告：检测到越狱专属依赖库（继续启动，相关功能可能不可用）-> \(unsupportedDeps.joined(separator: ", "))")
                NSLog("[GnoixContainer] ⚠️ 《%@》包含越狱专属依赖，已降级为警告继续启动: %@", app.name, unsupportedDeps.joined(separator: ", "))
            }
        }
        guard let infoData = try? Data(contentsOf: infoPlistURL),
              let info = (try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)) as? [String: Any] else {
            reportLaunchValidationFailure("Info.plist 缺失或无法解析", appPath: infoPlistURL.path)
            return
        }
        guard let executable = info["CFBundleExecutable"] as? String, !executable.isEmpty else {
            reportLaunchValidationFailure("Info.plist 缺少 CFBundleExecutable", appPath: infoPlistURL.path)
            return
        }

        let lcAppInfoURL = appBundleURL.appendingPathComponent("LCAppInfo.plist")
        guard let lcInfo = GnoixContainerService.shared.readAppInfo(folderName: app.folderName),
              let defaultUUID = lcInfo["LCDataUUID"] as? String,
              !defaultUUID.isEmpty else {
            reportLaunchValidationFailure("LCAppInfo.plist 缺失或 LCDataUUID 无效", appPath: lcAppInfoURL.path)
            return
        }
        // 多数据容器入口：app.dataUUID 可以是非默认容器，只要在容器清单内即合法
        let knownUUIDs = ((lcInfo["GnoixDataContainers"] as? [[String: Any]]) ?? []).compactMap { $0["uuid"] as? String }
        guard defaultUUID == app.dataUUID || knownUUIDs.contains(app.dataUUID) else {
            reportLaunchValidationFailure("列表中的容器 UUID 与 LCAppInfo.plist 不一致，请重新扫描", appPath: app.folderName)
            return
        }
        let diskUUID = app.dataUUID
        let dataURL = dataDirectory.appendingPathComponent(diskUUID, isDirectory: true)
        do {
            _ = try Self.createContainerDataDirectory(uuid: diskUUID, bundleId: app.bundleId, baseDirectory: dataDirectory, fileManager: fm)
        } catch {
            reportLaunchValidationFailure("容器数据目录未就绪：\(error.localizedDescription)。请先修复数据目录。", appPath: dataURL.path)
            return
        }

        let executableURL = appBundleURL.appendingPathComponent(executable)
        guard fm.fileExists(atPath: executableURL.path) else {
            self.launchingAppId = nil
            alertMessage = "找不到容器应用主程序：\(executable)"
            showingAlert = true
            NSLog("[GnoixContainer] 主可执行文件不存在: %@", executableURL.path)
            return
        }
        var executableStat = stat()
        guard lstat(executableURL.path, &executableStat) == 0,
              (executableStat.st_mode & S_IFMT) == S_IFREG,
              fm.isReadableFile(atPath: executableURL.path) else {
            reportLaunchValidationFailure("主程序不是可读取的普通文件", appPath: executableURL.path)
            return
        }

        let defaults = UserDefaults.standard
        defaults.set(false, forKey: UDKey.Container.keepSelectedWhenQuit)
        if withJIT {
            defaults.set(false, forKey: UDKey.Container.ignoreJITOnLaunch)
            GnoixWriteContainerBootLog("⚡️ 启动模式: 原生真 JIT 极速模式 (app=\(app.name))")
            NSLog("[GnoixContainer] ⚡️ 激活真 JIT 模式启动: %@", app.name)
        } else {
            defaults.set(true, forKey: UDKey.Container.ignoreJITOnLaunch)
            GnoixWriteContainerBootLog("🚀 启动模式: 免 JIT 容器模式 (app=\(app.name))")
            NSLog("[GnoixContainer] 🚀 激活免 JIT 模式启动: %@", app.name)
        }

        var certPassword = Self.loadJITLessCertificatePassword()
        if certPassword.isEmpty {
            certPassword = UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword) ?? ""
        }
        if !certPassword.isEmpty {
            defaults.set(certPassword, forKey: UDKey.Container.certificatePassword)
        }
        defaults.removeObject(forKey: "error")

        // 确保 Documents/Tweaks 目录存在并按需更新 TweakLoader 软链接（已指向当前宿主时 0 写盘）
        let docsDir = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let tweaksDir = docsDir.appendingPathComponent("Tweaks")
        if !fm.fileExists(atPath: tweaksDir.path) {
            try? fm.createDirectory(at: tweaksDir, withIntermediateDirectories: true)
        }
        let tweakLoaderSymlink = tweaksDir.appendingPathComponent("TweakLoader.dylib")
        let bundleTweakLoader = Bundle.main.bundleURL.appendingPathComponent("Frameworks/TweakLoader.dylib")
        if fm.fileExists(atPath: bundleTweakLoader.path) {
            let currentDest = try? fm.destinationOfSymbolicLink(atPath: tweakLoaderSymlink.path)
            if currentDest != bundleTweakLoader.path {
                try? fm.removeItem(at: tweakLoaderSymlink)
                try? fm.createSymbolicLink(at: tweakLoaderSymlink, withDestinationURL: bundleTweakLoader)
            }
        }
        // TweakLoader 构造器会把 Documents/Tweaks 下任何非隐藏条目计入“存在插件”；
        // 旧版本把签名缓存标签写在该目录内，导致零插件也误判并提前加载 CydiaSubstrate。
        // 这里清理历史残留标签，新标签改存 Documents 根目录，避免污染 TweakLoader 扫描。
        let legacyTweaksTag = tweaksDir.appendingPathComponent(".gnoix_signed_tag")
        if fm.fileExists(atPath: legacyTweaksTag.path) {
            try? fm.removeItem(at: legacyTweaksTag)
            GnoixWriteContainerBootLog("🧹 已清理 Documents/Tweaks 内遗留签名标签，避免误触发 CydiaSubstrate 预加载")
        }

        let appTweaksDir = getTweaksDirectory(for: app)
        let enabledTweaks = getTweaks(for: app).filter { $0.isEnabled }
        let sharedPaths = enabledSharedTweakPaths(for: app)

        var tweakLoaderInjectChanged = false
        var tweakLoaderInjected = false
        var wasPatchedInThisLaunch = false

        var lcDict = lcInfo
        let isUserCustomCompat = (lcDict["GnoixUserCustomCompat"] as? Bool) == true
        let userSafeMode = (lcDict["GnoixUserSafeMode"] as? Bool) == true
        // 仅当确实存在已启用插件时才把 TweakLoader 作为主程序静态依赖提前加载；
        // 零插件/安全模式改为让官方 LCBootstrap 在客态 dlopen 初始化完成后再动态加载 TweakLoader，
        // 保留 UIKit GuestHooks 兼容层同时避免 TweakLoader/CydiaSubstrate 在客态初始化前污染进程。
        let needsStaticTweakLoader = !userSafeMode && (!enabledTweaks.isEmpty || !sharedPaths.isEmpty)

        // 每次启动都重算（仅扫描 Mach-O load commands，极轻量）：
        // 除 chained fixups 段数外，还检测 iOS 27 的 LC_SYMTAB 字符串池未 8 字节对齐，
        // 避免旧安装数据里的 segCountMismatch=0 漏掉 bypass_linkedit_checks。
        lcDict["segCountMismatch"] = LCMachOHelper.hasChainedFixupsSegmentCountMismatch(executableURL.path)
        _ = Self.applyAutoSpoofSDKVersionIfNeeded(to: &lcDict, executablePath: executableURL.path)

        if !fastPathEligible {
            // 仅在首次启动、证书切换或上次签名异常时执行深度清理与 Mach-O 校验（日常启动 0 毫秒跳过）
            let lcTweaksDir = docsDir.appendingPathComponent("LiveContainer/Tweaks")
            for dir in [tweaksDir, lcTweaksDir, appTweaksDir] {
                let straySubstrate = dir.appendingPathComponent("CydiaSubstrate.framework")
                if (try? fm.attributesOfItem(atPath: straySubstrate.path)) != nil {
                    try? fm.removeItem(at: straySubstrate)
                }
            }
            let guestFrameworksDir = appBundleURL.appendingPathComponent("Frameworks", isDirectory: true)
            let guestTweakLoader = guestFrameworksDir.appendingPathComponent("TweakLoader.dylib")
            if (try? fm.attributesOfItem(atPath: guestTweakLoader.path)) != nil {
                try? fm.removeItem(at: guestTweakLoader)
                tweakLoaderInjectChanged = true
            }

            // 自动校验并恢复客态原始 Info.plist 的 CFBundleIdentifier
            let guestInfoPlistURL = appBundleURL.appendingPathComponent("Info.plist")
            if let plistData = try? Data(contentsOf: guestInfoPlistURL),
               var guestPlist = (try? PropertyListSerialization.propertyList(from: plistData, options: .mutableContainersAndLeaves, format: nil)) as? [String: Any],
               let curId = guestPlist["CFBundleIdentifier"] as? String,
               curId != app.bundleId {
                guestPlist["CFBundleIdentifier"] = app.bundleId
                if let newPlistData = try? PropertyListSerialization.data(fromPropertyList: guestPlist, format: .xml, options: 0) {
                    try? newPlistData.write(to: guestInfoPlistURL, options: .atomic)
                    try? fm.removeItem(at: signTagURL)
                }
            }

            if !LCMachOHelper.isMachOProperlyPatchedDylib(executableURL.path) {
                do {
                    try LCMachOHelper.patchExecutable(forContainer: executableURL.path)
                    wasPatchedInThisLaunch = true
                } catch {
                    alertMessage = "容器启动准备失败：\(error.localizedDescription)"
                    showingAlert = true
                    return
                }
            }
            chmod(executableURL.path, 0o755)
        }

        // TweakLoader 加载策略（每次启动轻量校验，仅在状态变化时触发一次重签）：
        if needsStaticTweakLoader {
            let injectRes = LCMachOHelper.injectTweakLoaderLoadCommand(intoExecutable: executableURL.path)
            if injectRes == 2 {
                tweakLoaderInjectChanged = true
                tweakLoaderInjected = true
                GnoixWriteContainerBootLog("🧩 已启用插件：按官方 LC 规范注入弱依赖 TweakLoader，本次启动将自动重签")
            } else if injectRes == 1 {
                tweakLoaderInjected = true
            } else {
                tweakLoaderInjected = false
                GnoixWriteContainerBootLog("⚠️ TweakLoader 注入失败（load command 空间不足），本次改由 LCBootstrap 在客态 dlopen 后动态加载兼容层（插件可能不生效）")
            }
        } else {
            if LCMachOHelper.neutralizeTweakLoaderLoadCommand(inExecutable: executableURL.path) {
                tweakLoaderInjectChanged = true
                GnoixWriteContainerBootLog("🧩 未启用插件/安全模式：已停用静态 TweakLoader，改由 LCBootstrap 在客态 dlopen 完成后动态加载 UI 兼容层")
            }
            tweakLoaderInjected = false
        }
        if tweakLoaderInjectChanged {
            try? fm.removeItem(at: signTagURL)
        }
        let tweakLoaderStaticActive = needsStaticTweakLoader && tweakLoaderInjected
        lcDict["dontInjectTweakLoader"] = !tweakLoaderStaticActive
        lcDict["dontLoadTweakLoader"] = userSafeMode
        GnoixWriteContainerBootLog("TweakLoader 策略: local=\(enabledTweaks.count) shared=\(sharedPaths.count) safe=\(userSafeMode) static=\(tweakLoaderStaticActive)")
        lcDict["hideLiveContainer"] = ((lcDict["GnoixUserExplicitHideLC"] as? Bool) == true || isUserCustomCompat)
            ? (lcDict["hideLiveContainer"] ?? false)
            : false
        lcDict["doUseLCBundleId"] = (isUserCustomCompat ? ((lcDict["doUseLCBundleId"] as? Bool) ?? false) : false)
        // 已有应用保留其历史选择（避免升级引入文件导入回归）；新安装应用默认按官方 LC 保持关闭。
        let userFixPicker = (lcDict["fixFilePicker"] as? Bool) ?? false
        let userFixPickerNew = (lcDict["fixFilePickerNew"] as? Bool) ?? userFixPicker
        let userDoSymlinkInbox = (lcDict["doSymlinkInbox"] as? Bool) ?? userFixPicker
        lcDict["fixFilePicker"] = userFixPicker
        lcDict["fixFilePickerNew"] = userFixPickerNew
        lcDict["doSymlinkInbox"] = userDoSymlinkInbox
        // 去自锁存：此处不得按 withJIT 回写 isJITNeeded/isJITEnabled。
        // 这两个键是用户在详情页显式设置的默认 JIT 偏好（唯一合法写入口是 setJITEnabled）；
        // withJIT 是一次性启动参数，回写会把一次性选择固化为默认偏好，或反过来抹掉用户偏好。
        // 本次启动的 JIT 语义已由参数本身经 writeLaunchHandoff(needInternalJIT:ignoreJIT:) 与
        // 多任务分支的 ignoreJITOnLaunch 传递；多任务子进程的 JIT 判定读 LCAppInfo 持久偏好，
        // 而所有现行多任务调用流中 withJIT 恒等于该偏好，移除回写行为不变。
        if lcDict["LCOrignalBundleIdentifier"] == nil || (lcDict["LCOrignalBundleIdentifier"] as? String)?.isEmpty == true {
            lcDict["LCOrignalBundleIdentifier"] = app.bundleId
        }

        // 将 Gnoix 专属插件与公共插件同步映射至官方 LC 标准目录 Documents/Tweaks/ 与 Documents/Tweaks/<app.folderName>/
        let syncResult = syncOfficialLCTweaksLayout(for: app, enabledAppTweaks: enabledTweaks, sharedPaths: sharedPaths)
        if let relativeFolder = syncResult.relativeFolder {
            lcDict[UDKey.Container.tweakFolder] = relativeFolder
        } else {
            lcDict.removeValue(forKey: UDKey.Container.tweakFolder)
        }
        if !sharedPaths.isEmpty {
            lcDict[UDKey.Container.sharedTweaks] = sharedPaths
        } else {
            lcDict.removeValue(forKey: UDKey.Container.sharedTweaks)
        }
        if syncResult.changed {
            try? fm.removeItem(at: docsDir.appendingPathComponent(".gnoix_global_tweaks_signed_tag"))
            try? fm.removeItem(at: docsDir.appendingPathComponent("Tweaks/.gnoix_signed_tag"))
        }

        if !NSDictionary(dictionary: lcDict).isEqual(to: lcInfo) {
            _ = GnoixContainerService.shared.writeAppInfo(folderName: app.folderName, info: lcDict)
        }

        // 第 3 批 hotd0g：停写 Documents/pass.txt 与 Documents/cert.p12 明文双文件轨（并清理存量）；
        // 仅保留非秘密的 embedded.mobileprovision 供容器启动使用。
        Self.cleanupLegacyCertificateFiles()
        let docProv = docsDir.appendingPathComponent("embedded.mobileprovision")
        if !fm.fileExists(atPath: docProv.path) {
            try? fm.copyItem(atPath: provPath, toPath: docProv.path)
        }

        if hadCrashLastError || wasPatchedInThisLaunch {
            try? fm.removeItem(at: signTagURL)
            UserDefaults.standard.removeObject(forKey: "error")
            UserDefaults.standard.removeObject(forKey: UDKey.Container.lastReportedError)
            UserDefaults.standard.removeObject(forKey: "GnoixContainer_PendingCodeSignInvalidation")
        } else {
            UserDefaults.standard.removeObject(forKey: "GnoixContainer_PendingCodeSignInvalidation")
        }

        // 待签名标记（安装时签名未完成写入 LCAppInfo）：与签名标签不匹配一样强制本次先补签
        let pendingSign = (lcInfo["GnoixPendingSign"] as? Bool) == true
        let needsSign = hadCrashLastError || wasPatchedInThisLaunch || !isTagExactMatch || tweakLoaderInjectChanged || pendingSign
        GnoixWriteContainerBootLog("启动准备 app=\(app.folderName), 极速通道=\(fastPathEligible), 需要重签=\(needsSign)")

        if needsSign {
            self.launchingAppId = app.id
            // 核心前置门禁：确保用于切片签名的 P12 私钥可被正确解密，杜绝因密码错误降级为 Ad-Hoc 导致 dlopen 报 errno=1 闪退
            guard ZSignBridge.verifyP12Data(p12Data, password: certPassword) else {
                self.launchingAppId = nil
                alertMessage = """
                ⚠️ 免 JIT 开发者证书私钥解密失败（密码不正确或私钥损坏）：

                若继续启动将导致系统内核拦截并闪退 (code signature invalid, errno=1)。

                【解决方法】：
                请在容器顶部点击【重新对齐】重新从当前 Apple ID 会话拉取凭据，或点击【导入 P12 证书】输入正确的私钥密码。
                """
                showingAlert = true
                self.isProcessing = false
                return
            }

            self.isProcessing = true
            NSLog("[GnoixContainer] 内核代码签名无效或证书变迁，为《%@》执行切片独立代码签名...", app.folderName)
            self.progressText = "正在校准切片签名..."
            self.progressValue = 0.5
            do {
                // 1. 深度对齐 LiveContainer 官方：重签前为全包补全 arm64e 切片 LIB64 标志
                LCMachOHelper.fixupAppBundleSlices(appBundleURL)

                // 2. 执行所有 Mach-O 切片代码签名 (内部自动完成对主可执行文件的 UUID 更新与安全 inode 刷新)
                try ZSignBridge.signContainerMachOFiles(
                    appBundleURL.path,
                    p12Data: p12Data,
                    password: certPassword,
                    provisionPath: provPath,
                    bundleId: hostBundleId
                )

                // 3. 校准应用包整体执行权限
                LCMachOHelper.ensureExecutablePermissions(forBundle: appBundleURL)

                try signatureTag.data(using: .utf8)?.write(to: signTagURL, options: .atomic)
                // 补签成功：清除安装时写入的待签名标记
                if pendingSign,
                   let curInfo = GnoixContainerService.shared.readAppInfo(folderName: app.folderName),
                   curInfo["GnoixPendingSign"] != nil {
                    _ = GnoixContainerService.shared.updateAppInfo(
                        folderName: app.folderName,
                        removeKeys: ["GnoixPendingSign"]
                    )
                }
                GnoixWriteContainerBootLog("启动前签名完成 app=\(app.folderName)")
                NSLog("[GnoixContainer] ✅ 切片签名完成并已写入当前证书加速缓存标签 (zsign-v9)")
                self.isProcessing = false
                self.progressText = ""
            } catch {
                try? fm.removeItem(at: signTagURL)
                let message = "容器签名未通过，已停止启动《\(app.name)》：\(error.localizedDescription)"
                GnoixWriteContainerBootLog(message)
                self.launchingAppId = nil
                alertMessage = message
                showingAlert = true
                self.isProcessing = false
                return
            }
        } else {
            GnoixWriteContainerBootLog("签名有效，极速启动 app=\(app.folderName), tag=\(signatureTag)")
            NSLog("[GnoixContainer] ⚡️ 检测到《%@》已具备有效切片签名，极速启动 (0 延迟)", app.folderName)
        }

        // 公共插件与全局插件目录独立维护签名缓存标签：无论主应用走极速启动还是重签，都能确保当前证书对公共插件有效，且切换插件不触发整包重签
        if !sharedPaths.isEmpty {
            let sharedTagURL = sharedTweaksDirectory.appendingPathComponent(".gnoix_signed_tag")
            let savedSharedTag = (try? String(contentsOf: sharedTagURL, encoding: .utf8)) ?? ""
            if savedSharedTag != signatureTag {
                resignTweaksDirectory(sharedTweaksDirectory, label: "公共沙盒插件库")
                try? signatureTag.data(using: .utf8)?.write(to: sharedTagURL, options: .atomic)
            }
        }
        let globalTweaksDir = docsDir.appendingPathComponent("Tweaks")
        if fm.fileExists(atPath: globalTweaksDir.path) {
            // 签名标签严禁写入 Documents/Tweaks 目录内部：TweakLoader 会把该目录任何额外条目当成插件存在，
            // 即使未启用任何插件也会提前加载 CydiaSubstrate，污染客态 dyld 初始化。
            let globalTagURL = docsDir.appendingPathComponent(".gnoix_global_tweaks_signed_tag")
            let savedGlobalTag = (try? String(contentsOf: globalTagURL, encoding: .utf8)) ?? ""
            if savedGlobalTag != signatureTag {
                resignTweaksDirectory(globalTweaksDir, label: "全局插件库(Documents/Tweaks)")
                try? signatureTag.data(using: .utf8)?.write(to: globalTagURL, options: .atomic)
            }
        }

        if multitask {
            defaults.set(!withJIT, forKey: UDKey.Container.ignoreJITOnLaunch)

            GnoixWriteContainerBootLog("🪟 提交多任务浮窗启动 app=\(app.folderName), dataUUID=\(diskUUID)")
            self.isProcessing = false
            self.progressText = ""
            self.launchingAppId = nil

            GnoixMultitaskManager.shared.launchOrFocus(app: app, dataUUID: diskUUID, overrideMaximized: overrideMaximized)
            recordAppOpened(app)
            DispatchQueue.main.async {
                ContainerShortcutManager.shared.recordAppLaunch(folderName: app.folderName)
                ContainerShortcutManager.shared.updateQuickActions(apps: self.installedApps)
            }
            return
        }

        let requestID = UUID().uuidString
        let needInternalJIT = withJIT && (AutoSignManager.shared.pairingFile != nil)
        // 单开内置 JIT 启动前先在宿主 UI 侧校验并挂载 DDI，避免扩展子进程首次下载约 20MB 镜像导致超时
        if needInternalJIT, !Self.isHostJITEnabled(), let pairing = AutoSignManager.shared.pairingFile {
            self.isProcessing = true
            self.progressText = "正在校验开发者镜像 (DDI)..."
            do {
                try await GnoixDeveloperDiskImageManager.shared.ensureMounted(pairing: pairing)
            } catch {
                GnoixWriteContainerBootLog("⚠️ 单开内置 JIT 预挂载 DDI 失败（继续交由辅助进程重试）: \(error.localizedDescription)")
                NSLog("[GnoixContainer] ⚠️ 单开内置 JIT 预挂载 DDI 失败: %@", error.localizedDescription)
            }
        }
        let launchTime = Date().timeIntervalSince1970
        // 多域写入 + 真实宿主 Documents：客态进程内切换时也能被冷启动的宿主读到（对齐 LCSwitcher 侧边栏）
        LCMachOHelper.writeLaunchHandoff(toHost: app.folderName,
                                         dataUUID: diskUUID,
                                         requestID: requestID,
                                         timestamp: launchTime,
                                         needInternalJIT: needInternalJIT,
                                         ignoreJIT: !withJIT)

        let docs: URL = {
            let real = LCMachOHelper.realHostDocumentsDirectory()
            if !real.isEmpty { return URL(fileURLWithPath: real) }
            return fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        }()

        // 仅在单任务快捷切换配置文件尚未落盘时补写（设置变更及初始化时已实时落盘，避免每次启动重复写盘）
        let switcherCfgPath = docs.appendingPathComponent("MultitaskControl/single_task_quick_switcher.plist").path
        if !fm.fileExists(atPath: switcherCfgPath) {
            GnoixMultitaskManager.shared.syncSingleTaskSwitcherConfigToDisk()
        }

        recordAppOpened(app)
        ContainerShortcutManager.shared.recordAppLaunch(folderName: app.folderName)

        GnoixWriteContainerBootLog("提交启动请求 requestID=\(requestID), app=\(app.folderName), dataUUID=\(diskUUID)")
        NSLog("[GnoixContainer] 🚀 准备启动容器应用: %@ (requestID: %@, folderName: %@, UUID: %@)", app.name, requestID, app.folderName, diskUUID)
        self.isProcessing = false
        self.progressText = ""
        self.launchingAppId = nil

        // 采用 LiveContainer 官方原生 LSApplicationWorkspace 唤醒 SpringBoard 冷启动重新加载应用
        if needsSign {
            sync()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                LCMachOHelper.relaunchHostApp()
            }
        } else {
            LCMachOHelper.relaunchHostApp()
        }
    }

    // MARK: - 删除容器应用

    public func deleteApp(_ app: ContainerAppItem, deleteData: Bool = true) {
        let fm = FileManager.default
        let appFolderURL = applicationsDirectory.appendingPathComponent(app.folderName)

        // 先读取完整数据容器列表（含多号小号容器），再移除 .app 目录
        let allProfiles = Self.collectDataProfileUUIDs(fromAppBundleURL: appFolderURL, fallbackUUID: app.dataUUID)

        // 统计其他仍安装应用的引用 UUID，避免误删共享数据容器
        var otherReferencedUUIDs = Set<String>()
        if let appBundles = try? fm.contentsOfDirectory(at: applicationsDirectory, includingPropertiesForKeys: nil) {
            for bundleURL in appBundles where bundleURL.pathExtension.lowercased() == "app" && bundleURL.lastPathComponent != app.folderName {
                for profile in Self.collectDataProfileUUIDs(fromAppBundleURL: bundleURL, fallbackUUID: "") {
                    otherReferencedUUIDs.insert(profile.uuid)
                }
            }
        }

        // 先终止该应用在多任务中的所有活跃会话（含各数据容器会话）
        if let running = GnoixMultitaskManager.shared.activeSession(for: app) {
            GnoixMultitaskManager.shared.terminateSession(running.id)
        }
        let profileUUIDSet = Set(allProfiles.map(\.uuid))
        for session in GnoixMultitaskManager.shared.sessions where profileUUIDSet.contains(session.id) || session.app.folderName == app.folderName {
            GnoixMultitaskManager.shared.terminateSession(session.id)
        }

        try? fm.removeItem(at: appFolderURL)
        Self.invalidateIconCache(for: appFolderURL)

        if deleteData {
            for profile in allProfiles where !otherReferencedUUIDs.contains(profile.uuid) {
                ContainerDataProfileManager.shared.clearIsolatedKeychain(for: profile.uuid, app: app)
                let dataFolderURL = dataDirectory.appendingPathComponent(profile.uuid)
                try? fm.removeItem(at: dataFolderURL)
            }
            NSLog("[GnoixContainer] 🗑️ 已删除《%@》及全部沙盒数据 (容器数=%d)", app.name, allProfiles.count)
        } else {
            let now = Date().timeIntervalSince1970
            for profile in allProfiles {
                let dataFolderURL = dataDirectory.appendingPathComponent(profile.uuid)
                guard fm.fileExists(atPath: dataFolderURL.path) else { continue }
                let infoURL = dataFolderURL.appendingPathComponent("LCContainerInfo.plist")
                var info: [String: Any] = (try? Data(contentsOf: infoURL)).flatMap {
                    (try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil)) as? [String: Any]
                } ?? [:]
                info["bundleId"] = app.bundleId
                info["appName"] = app.name
                info["profileName"] = profile.name
                info["isPrimary"] = (profile.uuid == app.dataUUID)
                info["preservedAt"] = now
                if let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) {
                    try? data.write(to: infoURL, options: .atomic)
                }
            }
            NSLog("[GnoixContainer] 📦 已卸载《%@》但保留沙盒数据 (容器数=%d)", app.name, allProfiles.count)
        }

        if let idx = pinnedAppIDs.firstIndex(of: app.id) {
            pinnedAppIDs.remove(at: idx)
            UserDefaults.standard.set(pinnedAppIDs, forKey: Self.pinnedAppsKey)
        }
        var datesDict = UserDefaults.standard.dictionary(forKey: Self.installDatesKey) as? [String: Double] ?? [:]
        datesDict.removeValue(forKey: app.id)
        UserDefaults.standard.set(datesDict, forKey: Self.installDatesKey)
        if appLaunchModes.removeValue(forKey: app.id) != nil {
            UserDefaults.standard.set(appLaunchModes, forKey: Self.appLaunchModesKey)
        }

        scanInstalledApps()
    }

    // MARK: - 重置容器应用沙盒数据

    public func resetAppData(_ app: ContainerAppItem) {
        let fm = FileManager.default
        let dataFolderURL = dataDirectory.appendingPathComponent(app.dataUUID)

        // 对齐官方 LiveContainer：清空数据时必须同时删除该容器在系统 Keychain 中的条目（alis = dataUUID），
        // 避免微信等强依赖 Keychain 加密密钥的 App 拿着旧密钥打开全新数据库导致异常/闪退。
        ContainerDataProfileManager.shared.clearIsolatedKeychain(for: app.dataUUID, app: app)
        try? fm.removeItem(at: dataFolderURL)
        _ = try? Self.createContainerDataDirectory(
            uuid: app.dataUUID,
            bundleId: app.bundleId,
            baseDirectory: dataDirectory,
            fileManager: fm
        )

        alertMessage = "🎉 已清空《\(app.name)》的所有本地沙盒缓存与偏好数据！"
        showingAlert = true
    }

    // MARK: - 重新为容器应用写入签名 (清除内核签名缓存并刷新 Mach-O)

    public func resignApp(_ app: ContainerAppItem) async -> (success: Bool, message: String) {
        let appFolderURL = applicationsDirectory.appendingPathComponent(app.folderName)
        guard FileManager.default.fileExists(atPath: appFolderURL.path) else {
            return (false, "未找到目标应用目录: \(app.folderName)")
        }

        await MainActor.run {
            self.isProcessing = true
            self.progressText = "正在为《\(app.name)》写入独立切片签名...\n请稍候..."
            self.progressValue = 0.2
        }
        defer {
            Task { @MainActor in
                self.isProcessing = false
            }
        }

        let (p12Data, p12Password, tempP12URL) = await resolveActiveSigningCredentials()
        let provisionPath = getEffectiveContainerProvisionPath()

        defer {
            if let tempP = tempP12URL {
                try? FileManager.default.removeItem(at: tempP)
            }
        }

        // 确保主二进制已转为 MH_DYLIB
        let infoPlistURL = appFolderURL.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: infoPlistURL),
           let plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
           let execName = plist["CFBundleExecutable"] as? String {
            let execURL = appFolderURL.appendingPathComponent(execName)
            if !LCMachOHelper.isMachODylib(execURL.path) {
                try? LCMachOHelper.patchExecutable(forContainer: execURL.path)
            }
            LCMachOHelper.fixupAppBundleSlices(appFolderURL)
            chmod(execURL.path, 0o755)
        }

        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        do {
            try ZSignBridge.signContainerMachOFiles(
                appFolderURL.path,
                p12Data: p12Data,
                password: p12Password,
                provisionPath: provisionPath,
                bundleId: hostBundleId
            )
            LCMachOHelper.ensureExecutablePermissions(forBundle: appFolderURL)
            let signatureTag = self.generateContainerSignatureTag(p12Data: p12Data, provisionPath: provisionPath)
            try? signatureTag.data(using: .utf8)?.write(to: appFolderURL.appendingPathComponent(".gnoix_signed_tag"))
            // 手动重签成功：清除安装时写入的待签名标记
            if let curInfo = GnoixContainerService.shared.readAppInfo(folderName: app.folderName),
               curInfo["GnoixPendingSign"] != nil {
                _ = GnoixContainerService.shared.updateAppInfo(
                    folderName: app.folderName,
                    removeKeys: ["GnoixPendingSign"]
                )
            }
            return (true, "🎉 成功为《\(app.name)》刷新并写入独立代码签名与全新 UUID！")
        } catch {
            return (false, "重签名失败: \(error.localizedDescription)")
        }
    }

    // MARK: - 辅助函数与图标内存缓存

    nonisolated private static func invalidateIconCache(for bundleURL: URL) {
        LCMachOHelper.invalidateAppIconCache(forBundleURL: bundleURL)
    }

    private func extractAppIcon(bundleURL: URL, plist: [String: Any]) -> UIImage? {
        // 容器列表的圆角由 SwiftUI 统一裁切；这里取方形原图（不套系统 IconServices 圆角遮罩），
        // 否则遮罩外的区域会被合成为不透明白底，深色模式下图标四角会漏出白边。
        return LCMachOHelper.extractAppIcon(forBundleURL: bundleURL, preferredStyle: 0, hasBorder: false)
    }

    // MARK: - 目录体积后台缓存 (持久化存储，杜绝每次切页重复递归遍历文件)
    private static let sizeCacheKey = "gnoix_container_persisted_app_sizes_v1"
    private static var appSizeCache: [String: String] = {
        return (UserDefaults.standard.dictionary(forKey: sizeCacheKey) as? [String: String]) ?? [:]
    }()

    private static func getCachedSize(for url: URL, modDate: Date? = nil) -> String? {
        // 1. 优先从内存字典获取
        if let size = appSizeCache[url.path] ?? appSizeCache[url.lastPathComponent] {
            return size
        }
        // 2. 尝试从持久化字典获取
        if let persisted = UserDefaults.standard.dictionary(forKey: sizeCacheKey) as? [String: String] {
            if let size = persisted[url.path] ?? persisted[url.lastPathComponent] {
                appSizeCache[url.path] = size
                return size
            }
        }
        return nil
    }

    private static func setCachedSize(_ sizeString: String, for url: URL, modDate: Date? = nil) {
        appSizeCache[url.path] = sizeString
        appSizeCache[url.lastPathComponent] = sizeString

        var dict = (UserDefaults.standard.dictionary(forKey: sizeCacheKey) as? [String: String]) ?? [:]
        dict[url.lastPathComponent] = sizeString
        UserDefaults.standard.set(dict, forKey: sizeCacheKey)
    }

    public static func invalidateCachedSize(for url: URL) {
        appSizeCache.removeValue(forKey: url.path)
        appSizeCache.removeValue(forKey: url.lastPathComponent)
        var dict = (UserDefaults.standard.dictionary(forKey: sizeCacheKey) as? [String: String]) ?? [:]
        dict.removeValue(forKey: url.lastPathComponent)
        UserDefaults.standard.set(dict, forKey: sizeCacheKey)
    }

    nonisolated private static func calculateDirectorySizeAsync(url: URL) -> String {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: []) else {
            return "0 MB"
        }
        var totalBytes: Int64 = 0
        for case let fileURL as URL in enumerator {
            let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            totalBytes += Int64(size)
        }
        let mb = Double(totalBytes) / 1024.0 / 1024.0
        return String(format: "%.1f MB", mb)
    }

    private func calculateDirectorySize(url: URL) -> String {
        if let cached = Self.getCachedSize(for: url) {
            return cached
        }
        let computed = Self.calculateDirectorySizeAsync(url: url)
        Self.setCachedSize(computed, for: url)
        return computed
    }

    /// 智能解析 App 真实显示名称，优先读取本地化 InfoPlist.strings 与主配置，彻底杜绝显示 Runner 或空包名
    nonisolated public static func resolveAppOriginalName(bundleURL: URL, plist: [String: Any], fallbackIPAFileName: String? = nil) -> String {
        let lprojFolders = ["zh-Hans.lproj", "zh_CN.lproj", "zh-Hant.lproj", "Base.lproj", "en.lproj"]
        for lproj in lprojFolders {
            let stringsURL = bundleURL.appendingPathComponent(lproj).appendingPathComponent("InfoPlist.strings")
            if let data = try? Data(contentsOf: stringsURL),
               let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
                if let name = (dict["CFBundleDisplayName"] as? String) ?? (dict["CFBundleName"] as? String),
                   !name.isEmpty && name != "Runner" && name != "App" {
                    return name.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        if let dispName = plist["CFBundleDisplayName"] as? String, !dispName.isEmpty && dispName != "Runner" && dispName != "App" {
            return dispName.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let bundleName = plist["CFBundleName"] as? String, !bundleName.isEmpty && bundleName != "Runner" && bundleName != "App" {
            return bundleName.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let ipaName = fallbackIPAFileName, !ipaName.isEmpty && ipaName != "Runner" {
            let clean = (ipaName as NSString).deletingPathExtension
            if !clean.isEmpty && clean != "Runner" {
                return clean.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        let folderBase = bundleURL.deletingPathExtension().lastPathComponent
        if folderBase != "Runner" && !folderBase.isEmpty {
            return folderBase
        }

        if let bundleId = plist["CFBundleIdentifier"] as? String, let lastSegment = bundleId.split(separator: ".").last, !lastSegment.isEmpty && lastSegment != "Runner" {
            return String(lastSegment)
        }

        return "应用"
    }

    public func resolveAppOriginalName(bundleURL: URL, plist: [String: Any], fallbackIPAFileName: String? = nil) -> String {
        return Self.resolveAppOriginalName(bundleURL: bundleURL, plist: plist, fallbackIPAFileName: fallbackIPAFileName)
    }

    // MARK: - 沙盒插件 (Dylib / Tweak) 与公共沙盒插件库

    /// 沙盒公共插件目录 (Documents/SharedTweaks，自动创建)
    public var sharedTweaksDirectory: URL {
        let dir = applicationsDirectory.deletingLastPathComponent().appendingPathComponent("SharedTweaks", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// 获取指定沙盒容器应用的独立插件目录 (自动创建)
    public func getTweaksDirectory(for app: ContainerAppItem) -> URL {
        let appBundleURL = applicationsDirectory.appendingPathComponent(app.folderName, isDirectory: true)
        let tweaksDir = appBundleURL.appendingPathComponent("Tweaks", isDirectory: true)
        if !FileManager.default.fileExists(atPath: tweaksDir.path) {
            try? FileManager.default.createDirectory(at: tweaksDir, withIntermediateDirectories: true)
        }
        return tweaksDir
    }

    /// 扫描指定插件目录中的所有动态库 (.dylib / .dylib.disabled)
    private func parseTweakItems(in tweaksDir: URL) -> [ContainerTweakItem] {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(at: tweaksDir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) else {
            return []
        }

        var tweaks: [ContainerTweakItem] = []
        for url in contents {
            let fileName = url.lastPathComponent
            let lowerName = fileName.lowercased()
            guard !fileName.hasPrefix("."),
                  lowerName != "tweakloader.dylib",
                  lowerName != "gnoixtweakloader.dylib",
                  lowerName != "lcswitcher.dylib" else { continue }

            let isEnabled: Bool
            let displayName: String

            if fileName.lowercased().hasSuffix(".dylib") {
                isEnabled = true
                displayName = (fileName as NSString).deletingPathExtension
            } else if fileName.lowercased().hasSuffix(".dylib.disabled") {
                isEnabled = false
                let base = (fileName as NSString).deletingPathExtension
                displayName = (base as NSString).deletingPathExtension
            } else {
                continue
            }

            let attr = (try? fm.attributesOfItem(atPath: url.path)) ?? [:]
            let fileSize = (attr[.size] as? Int64) ?? 0
            let modDate = (attr[.modificationDate] as? Date) ?? Date()
            let sizeStr = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)

            tweaks.append(ContainerTweakItem(
                id: fileName,
                name: displayName,
                fileName: fileName,
                fileURL: url,
                fileSizeString: sizeStr,
                isEnabled: isEnabled,
                modifiedDate: modDate
            ))
        }

        return tweaks.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 读取指定应用安装的所有插件列表 (按状态解析 .dylib 与 .dylib.disabled)
    public func getTweaks(for app: ContainerAppItem) -> [ContainerTweakItem] {
        parseTweakItems(in: getTweaksDirectory(for: app))
    }

    /// 读取所有已添加的公共插件列表
    public func getSharedTweaks() -> [ContainerTweakItem] {
        parseTweakItems(in: sharedTweaksDirectory).filter { $0.isEnabled }
    }

    private var embeddedTweaksCache: [String: [ContainerTweakItem]] = [:]
    private var activeTweakCountCache: [String: Int] = [:]
    private var pendingTweakCountFolders: Set<String> = []
    private var tweakCountBatchWorkItem: DispatchWorkItem?
    private var tweakCountGeneration: Int = 0

    /// 排除系统/Swift/Hook 运行时基础库，避免误将运行依赖识别为可关闭的内置插件
    nonisolated private static func isRuntimeOrSystemDylib(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        let base = lower.hasSuffix(".disabled") ? String(lower.dropLast(".disabled".count)) : lower
        if base.hasPrefix("libswift") || base.hasPrefix("libobjc") || base.hasPrefix("libclang") ||
            base.hasPrefix("libsystem") || base.hasPrefix("libc++") {
            return true
        }
        let reserved: Set<String> = [
            "tweakloader.dylib",
            "gnoixtweakloader.dylib",
            "lcswitcher.dylib",
            "lcsingletaskswitcher.dylib",
            "testjitless.dylib",
            "zsign.dylib",
            "cydiasubstrate.dylib",
            "libsubstrate.dylib",
            "libellekit.dylib",
            "libhooker.dylib",
            "libsubstitute.dylib",
            "substratebootstrap.dylib",
            "substrateinserter.dylib",
            "substrateloader.dylib",
            "tweakinject.dylib",
            "libsubstrate-shim.dylib",
            "orion.dylib"
        ]
        return reserved.contains(base)
    }

    /// 递归收集安装包内嵌的原始动态库文件（.dylib / .dylib.disabled），跳过框架目录/扩展/签名目录避免误扫；
    /// 同时跳过 Gnoix 沙盒导入插件目录 Tweaks，避免导入插件被重复识别为应用内置插件并重复计数。
    private func embeddedDylibCandidateURLs(in appBundleURL: URL) -> [URL] {
        let fm = FileManager.default
        var urls: [URL] = []
        let skipDirNames: Set<String> = ["_codesignature", "plugins", "watch", "extensions", "tweaks"]
        guard let enumerator = fm.enumerator(
            at: appBundleURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        for case let url as URL in enumerator {
            let lowerName = url.lastPathComponent.lowercased()
            let rv = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if rv?.isDirectory == true {
                // 不进入框架/扩展/签名内部：框架内部二进制不是“可直接开关的内置 dylib 插件”
                if skipDirNames.contains(lowerName) ||
                    url.pathExtension.lowercased() == "framework" ||
                    url.pathExtension.lowercased() == "appex" ||
                    url.pathExtension.lowercased() == "app" {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard rv?.isRegularFile == true else { continue }
            if lowerName.hasSuffix(".dylib") || lowerName.hasSuffix(".dylib.disabled") {
                urls.append(url)
            }
        }
        return urls.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// 扫描安装包内自带的已注入插件（递归识别 .app 内的 .dylib / .dylib.disabled）
    /// 说明：旧实现只认主可执行文件 LC_LOAD_DYLIB 中“路径最后一段文件名”的严格匹配，
    /// 部分注入方式（@rpath / 别名 / 由子框架间接加载 / 已被签名工具重写 load command）会导致列表为空；
    /// 这里改为优先匹配主程序加载表，同时兜底扫描安装包内所有原始 .dylib，确保内置插件稳定显示。
    public func getEmbeddedTweaks(for app: ContainerAppItem, forceRefresh: Bool = false) -> [ContainerTweakItem] {
        if !forceRefresh, let cached = embeddedTweaksCache[app.folderName] {
            return cached
        }
        let fm = FileManager.default
        let appBundleURL = applicationsDirectory.appendingPathComponent(app.folderName, isDirectory: true)
        let infoPlistURL = appBundleURL.appendingPathComponent("Info.plist")
        let execName = (NSDictionary(contentsOf: infoPlistURL)?["CFBundleExecutable"] as? String)
            ?? app.folderName.replacingOccurrences(of: ".app", with: "")
        let execPath = appBundleURL.appendingPathComponent(execName).path

        let loadedPaths = LCMachOHelper.loadedDylibPaths(inExecutable: execPath)
        let loadedFileNames = Set(loadedPaths.map { ($0 as NSString).lastPathComponent.lowercased() })

        var items: [ContainerTweakItem] = []
        var seenBaseNames: Set<String> = []
        var scannedNames: [String] = []

        for url in embeddedDylibCandidateURLs(in: appBundleURL) {
            let fileName = url.lastPathComponent
            let lower = fileName.lowercased()
            let isEnabled: Bool
            let baseDylibName: String
            let displayName: String

            if lower.hasSuffix(".dylib.disabled") {
                isEnabled = false
                baseDylibName = String(fileName.dropLast(".disabled".count))
                displayName = (baseDylibName as NSString).deletingPathExtension
            } else {
                isEnabled = true
                baseDylibName = fileName
                displayName = (fileName as NSString).deletingPathExtension
            }

            if Self.isRuntimeOrSystemDylib(baseDylibName) { continue }
            let baseLower = baseDylibName.lowercased()
            guard !seenBaseNames.contains(baseLower) else { continue }
            seenBaseNames.insert(baseLower)
            scannedNames.append(fileName)

            let attr = (try? fm.attributesOfItem(atPath: url.path)) ?? [:]
            let fileSize = (attr[.size] as? Int64) ?? 0
            let modDate = (attr[.modificationDate] as? Date) ?? Date()
            let sizeStr = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)

            items.append(ContainerTweakItem(
                id: "embedded::\(url.path)",
                name: displayName,
                fileName: fileName,
                fileURL: url,
                fileSizeString: sizeStr,
                isEnabled: isEnabled,
                modifiedDate: modDate
            ))
        }

        let sorted = items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        embeddedTweaksCache[app.folderName] = sorted
        return sorted
    }

    /// 切换应用内置插件的启用/禁用状态（关闭时自动将主程序对该库的 LC_LOAD_DYLIB 转为弱引用，避免 dyld 缺库闪退）
    public func toggleEmbeddedTweak(_ tweak: ContainerTweakItem, isEnabled: Bool, for app: ContainerAppItem) throws {
        let fm = FileManager.default
        let currentURL = tweak.fileURL
        guard fm.fileExists(atPath: currentURL.path) else { return }

        let dirURL = currentURL.deletingLastPathComponent()
        let appBundleURL = applicationsDirectory.appendingPathComponent(app.folderName, isDirectory: true)
        let infoPlistURL = appBundleURL.appendingPathComponent("Info.plist")
        let execName = (NSDictionary(contentsOf: infoPlistURL)?["CFBundleExecutable"] as? String)
            ?? app.folderName.replacingOccurrences(of: ".app", with: "")
        let execPath = appBundleURL.appendingPathComponent(execName).path

        let targetName: String
        if isEnabled {
            targetName = tweak.fileName.hasSuffix(".disabled")
                ? String(tweak.fileName.dropLast(".disabled".count))
                : tweak.fileName
        } else {
            // 关闭内置插件前必须先把主二进制对该库的强依赖降级为弱依赖，否则 dyld 会报 Library not loaded 闪退
            let baseDylibName = tweak.fileName.hasSuffix(".disabled")
                ? String(tweak.fileName.dropLast(".disabled".count))
                : tweak.fileName
            _ = LCMachOHelper.weakenDylibLoadCommand(baseDylibName, inExecutable: execPath)
            targetName = tweak.fileName.hasSuffix(".disabled") ? tweak.fileName : "\(tweak.fileName).disabled"
        }

        let targetURL = dirURL.appendingPathComponent(targetName)
        if currentURL != targetURL {
            if fm.fileExists(atPath: targetURL.path) {
                try fm.removeItem(at: targetURL)
            }
            try fm.moveItem(at: currentURL, to: targetURL)
        }

        // Mach-O 头或内置动态库状态已变化，清除签名标签以便下次启动自动重签
        invalidateSignatureTag(for: app)
        invalidateTweakCountCache(for: app.folderName)
        objectWillChange.send()
    }

    /// 非阻塞读取应用启用插件数量：命中内存缓存立即返回，未命中则合并入后台批扫描
    public func cachedActiveTweakCount(for app: ContainerAppItem) -> Int {
        if let cached = activeTweakCountCache[app.folderName] {
            return cached
        }
        pendingTweakCountFolders.insert(app.folderName)
        scheduleBackgroundTweakCountScan()
        return 0
    }

    /// 失效插件计数缓存（folderName 为 nil 时清空全部缓存）
    public func invalidateTweakCountCache(for folderName: String? = nil) {
        tweakCountGeneration += 1
        if let folderName {
            activeTweakCountCache.removeValue(forKey: folderName)
            embeddedTweaksCache.removeValue(forKey: folderName)
        } else {
            activeTweakCountCache.removeAll()
            pendingTweakCountFolders.removeAll()
            tweakCountBatchWorkItem?.cancel()
            tweakCountBatchWorkItem = nil
        }
    }

    /// 预热指定应用列表的插件数量缓存（后台一次性批量扫描，不阻塞主线程）
    public func prewarmTweakCounts(for apps: [ContainerAppItem]) {
        guard !apps.isEmpty else { return }
        for app in apps {
            pendingTweakCountFolders.insert(app.folderName)
        }
        scheduleBackgroundTweakCountScan()
    }

    private func scheduleBackgroundTweakCountScan() {
        tweakCountBatchWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.runPendingTweakCountScan()
        }
        tweakCountBatchWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025, execute: workItem)
    }

    private func runPendingTweakCountScan() {
        guard !pendingTweakCountFolders.isEmpty else { return }
        let generation = tweakCountGeneration
        let folders = Array(pendingTweakCountFolders)
        pendingTweakCountFolders.removeAll()

        let appsDir = applicationsDirectory
        let sharedDir = sharedTweaksDirectory
        let globalShared = globalAllAppsSharedTweakFileNames()
        var enabledSharedByFolder: [String: Set<String>] = [:]
        var cachedEmbeddedCounts: [String: Int] = [:]
        for folder in folders {
            let key = "Gnoix_EnabledSharedTweaks_\(folder)"
            let saved = UserDefaults.standard.stringArray(forKey: key) ?? []
            enabledSharedByFolder[folder] = Set(saved).union(globalShared)
            if let cachedEmbedded = embeddedTweaksCache[folder] {
                cachedEmbeddedCounts[folder] = cachedEmbedded.filter { $0.isEnabled }.count
            }
        }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let sharedEnabledNames = Self.scanEnabledDylibFileNames(in: sharedDir)
            var computedCounts: [String: Int] = [:]
            computedCounts.reserveCapacity(folders.count)

            for folder in folders {
                let appBundleURL = appsDir.appendingPathComponent(folder, isDirectory: true)
                let tweaksDir = appBundleURL.appendingPathComponent("Tweaks", isDirectory: true)
                let appCount = Self.scanEnabledDylibFileNames(in: tweaksDir).count
                let enabledShared = enabledSharedByFolder[folder] ?? []
                let sharedCount = enabledShared.intersection(sharedEnabledNames).count
                let embeddedCount: Int
                if let cached = cachedEmbeddedCounts[folder] {
                    embeddedCount = cached
                } else {
                    embeddedCount = Self.countEnabledEmbeddedDylibs(in: appBundleURL)
                }
                computedCounts[folder] = appCount + sharedCount + embeddedCount
            }

            Task { @MainActor [weak self] in
                guard let self, self.tweakCountGeneration == generation else { return }
                var didChange = false
                for (folder, count) in computedCounts {
                    let prev = self.activeTweakCountCache[folder] ?? 0
                    self.activeTweakCountCache[folder] = count
                    if prev != count {
                        didChange = true
                    }
                }
                if didChange {
                    self.objectWillChange.send()
                }
            }
        }
    }

    nonisolated private static func scanEnabledDylibFileNames(in directory: URL) -> Set<String> {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var names = Set<String>()
        for url in contents {
            let fileName = url.lastPathComponent
            let lower = fileName.lowercased()
            guard !fileName.hasPrefix("."),
                  lower.hasSuffix(".dylib"),
                  lower != "tweakloader.dylib",
                  lower != "gnoixtweakloader.dylib",
                  lower != "lcswitcher.dylib" else { continue }
            names.insert(fileName)
        }
        return names
    }

    nonisolated private static func countEnabledEmbeddedDylibs(in appBundleURL: URL) -> Int {
        let fm = FileManager.default
        let skipDirNames: Set<String> = ["_codesignature", "plugins", "watch", "extensions", "tweaks"]
        guard let enumerator = fm.enumerator(
            at: appBundleURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var seenBaseNames = Set<String>()
        for case let url as URL in enumerator {
            let lowerName = url.lastPathComponent.lowercased()
            let rv = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if rv?.isDirectory == true {
                if skipDirNames.contains(lowerName) ||
                    url.pathExtension.lowercased() == "framework" ||
                    url.pathExtension.lowercased() == "appex" ||
                    url.pathExtension.lowercased() == "app" {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard rv?.isRegularFile == true, lowerName.hasSuffix(".dylib") else { continue }
            let fileName = url.lastPathComponent
            if isRuntimeOrSystemDylib(fileName) { continue }
            seenBaseNames.insert(lowerName)
        }
        return seenBaseNames.count
    }

    /// 获取指定沙盒应用当前启用的插件总数（专属插件 + 真实存在的公共插件 + 内置插件）
    public func activeTweakCount(for app: ContainerAppItem) -> Int {
        let appTweaksCount = getTweaks(for: app).filter { $0.isEnabled }.count
        let sharedTweaksCount = enabledSharedTweakPaths(for: app).count
        let embeddedTweaksCount = getEmbeddedTweaks(for: app).filter { $0.isEnabled }.count
        let total = appTweaksCount + sharedTweaksCount + embeddedTweaksCount
        activeTweakCountCache[app.folderName] = total
        return total
    }

    private func sharedTweakDefaultsKey(for app: ContainerAppItem) -> String {
        "Gnoix_EnabledSharedTweaks_\(app.folderName)"
    }

    private let globalAllAppsSharedTweaksKey = "Gnoix_GlobalAllAppsSharedTweaks"

    /// 获取已开启「适用所有应用」的公共插件文件名集合
    public func globalAllAppsSharedTweakFileNames() -> Set<String> {
        let saved = UserDefaults.standard.stringArray(forKey: globalAllAppsSharedTweaksKey) ?? []
        return Set(saved)
    }

    /// 判断某个公共插件是否开启了「适用所有应用」
    public func isSharedTweakAppliedToAllApps(_ tweak: ContainerTweakItem) -> Bool {
        globalAllAppsSharedTweakFileNames().contains(tweak.fileName)
    }

    /// 立即将指定应用的公共插件清单同步写入 LCAppInfo.plist（确保快捷方式与 LCSwitcher 秒切也能立即生效）
    private func syncSharedTweaksToLCAppInfo(for app: ContainerAppItem) {
        guard var dict = GnoixContainerService.shared.readAppInfo(folderName: app.folderName) else {
            return
        }
        let sharedPaths = enabledSharedTweakPaths(for: app)
        if !sharedPaths.isEmpty {
            dict[UDKey.Container.sharedTweaks] = sharedPaths
            // 若未显式开启安全模式，同时顺手解除历史版本误锁的 dontLoadTweakLoader
            if (dict["GnoixUserSafeMode"] as? Bool) != true {
                dict["dontLoadTweakLoader"] = false
            }
        } else {
            dict.removeValue(forKey: UDKey.Container.sharedTweaks)
        }
        _ = GnoixContainerService.shared.writeAppInfo(folderName: app.folderName, info: dict)
    }

    /// 设置某个公共插件是否「适用所有应用」
    public func setSharedTweakAppliedToAllApps(_ tweak: ContainerTweakItem, enabled: Bool) {
        var current = globalAllAppsSharedTweakFileNames()
        if enabled {
            current.insert(tweak.fileName)
        } else {
            current.remove(tweak.fileName)
        }
        UserDefaults.standard.set(Array(current).sorted(), forKey: globalAllAppsSharedTweaksKey)
        for app in installedApps {
            syncSharedTweaksToLCAppInfo(for: app)
        }
        invalidateTweakCountCache(for: nil)
        objectWillChange.send()
    }

    public func enabledSharedTweakFileNames(for app: ContainerAppItem) -> Set<String> {
        let saved = UserDefaults.standard.stringArray(forKey: sharedTweakDefaultsKey(for: app)) ?? []
        return Set(saved).union(globalAllAppsSharedTweakFileNames())
    }

    public func isSharedTweakEnabled(_ tweak: ContainerTweakItem, for app: ContainerAppItem) -> Bool {
        enabledSharedTweakFileNames(for: app).contains(tweak.fileName)
    }

    public func setSharedTweak(_ tweak: ContainerTweakItem, enabled: Bool, for app: ContainerAppItem) {
        var current = enabledSharedTweakFileNames(for: app)
        if enabled {
            current.insert(tweak.fileName)
        } else {
            current.remove(tweak.fileName)
        }
        UserDefaults.standard.set(Array(current).sorted(), forKey: sharedTweakDefaultsKey(for: app))
        syncSharedTweaksToLCAppInfo(for: app)
        invalidateTweakCountCache(for: app.folderName)
        objectWillChange.send()
    }

    public func enabledSharedTweakPaths(for app: ContainerAppItem) -> [String] {
        let enabledNames = enabledSharedTweakFileNames(for: app)
        guard !enabledNames.isEmpty else { return [] }
        return getSharedTweaks()
            .filter { enabledNames.contains($0.fileName) }
            .map { $0.fileURL.path }
    }

    /// 切换插件启用或停用状态 (瞬时重命名，无需修改 Mach-O)
    public func toggleTweak(_ tweak: ContainerTweakItem, isEnabled: Bool, for app: ContainerAppItem) throws {
        let tweaksDir = getTweaksDirectory(for: app)
        let fm = FileManager.default
        let currentURL = tweak.fileURL

        let targetFileName: String
        if isEnabled {
            if tweak.fileName.lowercased().hasSuffix(".disabled") {
                targetFileName = (tweak.fileName as NSString).deletingPathExtension
            } else {
                targetFileName = tweak.fileName
            }
        } else {
            if !tweak.fileName.lowercased().hasSuffix(".disabled") {
                targetFileName = tweak.fileName + ".disabled"
            } else {
                targetFileName = tweak.fileName
            }
        }

        let targetURL = tweaksDir.appendingPathComponent(targetFileName)
        if currentURL != targetURL {
            if fm.fileExists(atPath: targetURL.path) {
                try? fm.removeItem(at: targetURL)
            }
            try fm.moveItem(at: currentURL, to: targetURL)
        }

        invalidateSignatureTag(for: app)
    }

    /// 删除单个插件
    public func deleteTweak(_ tweak: ContainerTweakItem, for app: ContainerAppItem) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: tweak.fileURL.path) {
            try fm.removeItem(at: tweak.fileURL)
        }
        // 同步删除可能的同名 .plist
        let baseName = tweak.name
        let tweaksDir = getTweaksDirectory(for: app)
        let plistURL = tweaksDir.appendingPathComponent("\(baseName).plist")
        if fm.fileExists(atPath: plistURL.path) {
            try? fm.removeItem(at: plistURL)
        }
        invalidateSignatureTag(for: app)
    }

    /// 一键清空所有已注入插件
    public func cleanAllTweaks(for app: ContainerAppItem) throws {
        let tweaksDir = getTweaksDirectory(for: app)
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(at: tweaksDir, includingPropertiesForKeys: nil)
        for item in items {
            try? fm.removeItem(at: item)
        }
        invalidateSignatureTag(for: app)
    }

    /// 提取外部插件文件 (.dylib / .deb / .zip) 至目标目录
    private func extractTweakFiles(from sourceURL: URL, into targetDir: URL) async throws -> [String] {
        let fm = FileManager.default
        let ext = sourceURL.pathExtension.lowercased()
        var importedFileNames: [String] = []

        let needSecurityStop = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if needSecurityStop {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        if ext == "dylib" {
            let destURL = targetDir.appendingPathComponent(sourceURL.lastPathComponent)
            if fm.fileExists(atPath: destURL.path) {
                try? fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: sourceURL, to: destURL)
            _ = LCMachOHelper.patchTweakDylib(atPath: destURL.path)
            importedFileNames.append(destURL.lastPathComponent)

            let plistSourceURL = sourceURL.deletingPathExtension().appendingPathExtension("plist")
            if fm.fileExists(atPath: plistSourceURL.path) {
                let destPlist = targetDir.appendingPathComponent(plistSourceURL.lastPathComponent)
                try? fm.removeItem(at: destPlist)
                try? fm.copyItem(at: plistSourceURL, to: destPlist)
            }
        } else if ext == "deb" {
            let extracted = try DebExtractor.extractDylibs(from: sourceURL, to: targetDir)
            for name in extracted {
                let path = targetDir.appendingPathComponent(name).path
                _ = LCMachOHelper.patchTweakDylib(atPath: path)
            }
            importedFileNames.append(contentsOf: extracted)
        } else if ext == "zip" {
            let tempDir = fm.temporaryDirectory.appendingPathComponent("GnoixTweakZip_\(UUID().uuidString)")
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tempDir) }

            try fm.unzipItem(at: sourceURL, to: tempDir)
            if let enumerator = fm.enumerator(at: tempDir, includingPropertiesForKeys: [.isDirectoryKey]) {
                while let fileURL = enumerator.nextObject() as? URL {
                    let itemExt = fileURL.pathExtension.lowercased()
                    if itemExt == "dylib" {
                        let destURL = targetDir.appendingPathComponent(fileURL.lastPathComponent)
                        if fm.fileExists(atPath: destURL.path) {
                            try? fm.removeItem(at: destURL)
                        }
                        try fm.copyItem(at: fileURL, to: destURL)
                        _ = LCMachOHelper.patchTweakDylib(atPath: destURL.path)
                        importedFileNames.append(destURL.lastPathComponent)
                    } else if itemExt == "bundle" || itemExt == "framework" {
                        // 同步提取插件配套的 .bundle 资源包与 .framework 依赖库，避免复杂插件缺图标/文案或缺库闪退
                        let destURL = targetDir.appendingPathComponent(fileURL.lastPathComponent)
                        if fm.fileExists(atPath: destURL.path) {
                            try? fm.removeItem(at: destURL)
                        }
                        try? fm.copyItem(at: fileURL, to: destURL)
                        if itemExt == "framework" {
                            let binName = fileURL.deletingPathExtension().lastPathComponent
                            let binPath = destURL.appendingPathComponent(binName).path
                            _ = LCMachOHelper.patchTweakDylib(atPath: binPath)
                        }
                        enumerator.skipDescendants()
                    }
                }
            }
            if importedFileNames.isEmpty {
                throw DebExtractorError.noDylibFound
            }
        } else if ext == "gnoixplugin" || ext == "framework" {
            // 用户误把宿主插件当沙盒插件导入时，直接指出正确入口
            throw NSError(domain: "GnoixContainer", code: -2, userInfo: [NSLocalizedDescriptionKey: "这是 Gnoix 宿主插件（.\(ext)），不是沙盒插件。请在「设置 → Gnoix 插件」中导入。"])
        } else {
            throw NSError(domain: "GnoixContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "不支持的文件格式（沙盒插件仅支持 .dylib、.deb、.zip）"])
        }

        return importedFileNames
    }

    /// 导入外部插件至指定应用 (支持 .dylib, .deb, .zip)
    @discardableResult
    public func importTweak(from sourceURL: URL, for app: ContainerAppItem) async throws -> [String] {
        let tweaksDir = getTweaksDirectory(for: app)
        let importedFileNames = try await extractTweakFiles(from: sourceURL, into: tweaksDir)

        // 为新导入的动态库立即执行切片签名，确保 dlopen 不触发系统内核 SIGKILL
        resignTweaksDirectory(tweaksDir, label: app.name)
        invalidateSignatureTag(for: app)

        await MainActor.run {
            self.scanInstalledApps()
        }

        return importedFileNames
    }

    /// 导入沙盒插件至公共沙盒插件库 (支持 .dylib, .deb, .zip)
    @discardableResult
    public func importSharedTweak(from sourceURL: URL) async throws -> [String] {
        let importedFileNames = try await extractTweakFiles(from: sourceURL, into: sharedTweaksDirectory)
        resignTweaksDirectory(sharedTweaksDirectory, label: "公共沙盒插件库")
        await MainActor.run {
            self.invalidateTweakCountCache(for: nil)
            self.objectWillChange.send()
        }
        return importedFileNames
    }

    /// 删除公共插件
    public func deleteSharedTweak(_ tweak: ContainerTweakItem) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: tweak.fileURL.path) {
            try fm.removeItem(at: tweak.fileURL)
        }
        let plistURL = sharedTweaksDirectory.appendingPathComponent("\(tweak.name).plist")
        if fm.fileExists(atPath: plistURL.path) {
            try? fm.removeItem(at: plistURL)
        }
        var globalNames = globalAllAppsSharedTweakFileNames()
        if globalNames.remove(tweak.fileName) != nil {
            UserDefaults.standard.set(Array(globalNames).sorted(), forKey: globalAllAppsSharedTweaksKey)
        }
        // 同步清理所有应用对该已删公共插件的残留勾选记录，防止图标角标虚报
        for app in installedApps {
            let key = sharedTweakDefaultsKey(for: app)
            if var saved = UserDefaults.standard.stringArray(forKey: key), saved.contains(tweak.fileName) {
                saved.removeAll { $0 == tweak.fileName }
                UserDefaults.standard.set(saved, forKey: key)
            }
            syncSharedTweaksToLCAppInfo(for: app)
        }
        invalidateTweakCountCache(for: nil)
        objectWillChange.send()
    }

    /// 清空公共沙盒插件库
    public func cleanAllSharedTweaks() throws {
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(at: sharedTweaksDirectory, includingPropertiesForKeys: nil)
        for item in items {
            try? fm.removeItem(at: item)
        }
        UserDefaults.standard.removeObject(forKey: globalAllAppsSharedTweaksKey)
        for app in installedApps {
            UserDefaults.standard.removeObject(forKey: sharedTweakDefaultsKey(for: app))
            syncSharedTweaksToLCAppInfo(for: app)
        }
        objectWillChange.send()
    }

    /// 为指定插件目录执行切片签名 (防止系统内核报 code signature invalid, errno=1)
    public func resignTweaksDirectory(_ tweaksDir: URL, for app: ContainerAppItem) {
        resignTweaksDirectory(tweaksDir, label: app.name)
    }

    /// 将 Gnoix 公共插件与应用专属插件同步至官方 LC 标准目录：
    /// - 开启「适用所有应用」的公共插件 ➔ Documents/Tweaks/<name>.dylib（官方全局模块）
    /// - 应用专属插件 + 该应用单独勾选的公共插件 ➔ Documents/Tweaks/<app.folderName>/（官方 LCTweakFolder 相对子目录）
    private func syncOfficialLCTweaksLayout(
        for app: ContainerAppItem,
        enabledAppTweaks: [ContainerTweakItem],
        sharedPaths: [String]
    ) -> (relativeFolder: String?, changed: Bool) {
        let fm = FileManager.default
        let docsDir = applicationsDirectory.deletingLastPathComponent()
        let lcTweaksRoot = docsDir.appendingPathComponent("Tweaks", isDirectory: true)
        try? fm.createDirectory(at: lcTweaksRoot, withIntermediateDirectories: true)

        var changed = false

        // 1. 同步全局公共插件（适用所有应用）至 Documents/Tweaks/ 根目录
        let globalNames = globalAllAppsSharedTweakFileNames()
        let allSharedItems = getSharedTweaks()
        let sharedFileNamesSet = Set(allSharedItems.map { $0.fileName })

        // 清理已关闭「适用所有应用」的旧全局公共插件副本（保留 TweakLoader.dylib 及子目录）
        if let rootItems = try? fm.contentsOfDirectory(at: lcTweaksRoot, includingPropertiesForKeys: [.isDirectoryKey]) {
            for itemURL in rootItems {
                let name = itemURL.lastPathComponent
                if name == "TweakLoader.dylib" || name.hasPrefix(".") { continue }
                let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir { continue }
                if sharedFileNamesSet.contains(name) && !globalNames.contains(name) {
                    try? fm.removeItem(at: itemURL)
                    changed = true
                }
            }
        }
        for item in allSharedItems where globalNames.contains(item.fileName) {
            let dest = lcTweaksRoot.appendingPathComponent(item.fileName)
            let srcSize = (try? fm.attributesOfItem(atPath: item.fileURL.path)[.size] as? Int64) ?? -1
            let dstSize = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? -2
            if srcSize != dstSize {
                try? fm.removeItem(at: dest)
                if (try? fm.copyItem(at: item.fileURL, to: dest)) != nil {
                    changed = true
                }
            }
        }

        // 2. 同步当前应用专属插件 + 非全局勾选的公共插件至 Documents/Tweaks/<app.folderName>/
        let perAppSharedItems = sharedPaths.compactMap { path -> URL? in
            let url = URL(fileURLWithPath: path)
            return globalNames.contains(url.lastPathComponent) ? nil : url
        }
        let appSubDir = lcTweaksRoot.appendingPathComponent(app.folderName, isDirectory: true)
        var desiredFiles: [String: URL] = [:]
        for t in enabledAppTweaks {
            desiredFiles[t.fileName] = t.fileURL
        }
        for url in perAppSharedItems {
            desiredFiles[url.lastPathComponent] = url
        }

        if desiredFiles.isEmpty {
            if fm.fileExists(atPath: appSubDir.path) {
                try? fm.removeItem(at: appSubDir)
                changed = true
            }
            return (nil, changed)
        }

        try? fm.createDirectory(at: appSubDir, withIntermediateDirectories: true)
        // 移除不再启用的旧文件
        if let existing = try? fm.contentsOfDirectory(at: appSubDir, includingPropertiesForKeys: nil) {
            for url in existing {
                let name = url.lastPathComponent
                if name.hasPrefix(".") { continue }
                if desiredFiles[name] == nil {
                    try? fm.removeItem(at: url)
                    changed = true
                }
            }
        }
        // 复制新增或变更的插件文件
        for (name, srcURL) in desiredFiles {
            let destURL = appSubDir.appendingPathComponent(name)
            let srcSize = (try? fm.attributesOfItem(atPath: srcURL.path)[.size] as? Int64) ?? -1
            let dstSize = (try? fm.attributesOfItem(atPath: destURL.path)[.size] as? Int64) ?? -2
            if srcSize != dstSize {
                try? fm.removeItem(at: destURL)
                if (try? fm.copyItem(at: srcURL, to: destURL)) != nil {
                    changed = true
                }
            }
        }
        return (app.folderName, changed)
    }

    public func resignTweaksDirectory(_ tweaksDir: URL, label: String) {
        let fm = FileManager.default
        var hasSignableBinary = false
        if let enumerator = fm.enumerator(at: tweaksDir, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            for case let url as URL in enumerator {
                let name = url.lastPathComponent
                let lower = name.lowercased()
                if name.hasPrefix(".") || lower == "tweakloader.dylib" { continue }
                let isSym = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
                if isSym { continue }
                if lower.hasSuffix(".dylib") || lower.hasSuffix(".framework") {
                    hasSignableBinary = true
                    break
                }
            }
        }
        guard hasSignableBinary else { return }

        // 避免 ZSign 误跟随官方 LC 创建的 TweakLoader.dylib 软链接去写只读宿主包（LCBootstrap 启动时会自动重建该软链接）
        let tlSymlink = tweaksDir.appendingPathComponent("TweakLoader.dylib")
        if let attrs = try? fm.attributesOfItem(atPath: tlSymlink.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            try? fm.removeItem(at: tlSymlink)
        }

        guard let p12Data = UserDefaults.standard.data(forKey: UDKey.Container.certificateData), p12Data.count >= 500 else {
            return
        }
        var certPassword = Self.loadJITLessCertificatePassword()
        if certPassword.isEmpty {
            certPassword = UserDefaults.standard.string(forKey: UDKey.Container.certificatePassword) ?? ""
        }
        let provPath = getEffectiveContainerProvisionPath()
        let hostBundleId = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"

        do {
            try ZSignBridge.signContainerMachOFiles(
                tweaksDir.path,
                p12Data: p12Data,
                password: certPassword,
                provisionPath: provPath,
                bundleId: hostBundleId
            )
            NSLog("[GnoixContainer] ✅ 成功为 [%@] 的插件目录执行切片独立签名", label)
        } catch {
            NSLog("[GnoixContainer] ⚠️ 插件切片签名失败: %@", error.localizedDescription)
        }
    }

    /// 清除签名缓存加速标签，使下次启动重新校验并签名
    public func invalidateSignatureTag(for app: ContainerAppItem) {
        let appBundleURL = applicationsDirectory.appendingPathComponent(app.folderName, isDirectory: true)
        let signTagURL = appBundleURL.appendingPathComponent(".gnoix_signed_tag")
        try? FileManager.default.removeItem(at: signTagURL)
        invalidateTweakCountCache(for: app.folderName)
    }
}

@objc(GnoixMultitaskJITBridge)
public final class GnoixMultitaskJITBridge: NSObject {
    @objc(enableJITForPID:completion:)
    public static func enableJIT(forPID pid: pid_t, completion: @escaping (Bool, String?) -> Void) {
        let isTXM = ProcessInfo.processInfo.gnoixHasTXM
        Task {
            do {
                let pairing = await MainActor.run { AutoSignManager.shared.pairingFile }
                if let pairing {
                    try await GnoixDeveloperDiskImageManager.shared.ensureMounted(pairing: pairing)
                }
                do {
                    if isTXM && pid != getpid() {
                        try await SideRemoteInstallerService.shared.startTXMDebuggerSession(pid: pid)
                    } else {
                        try await SideRemoteInstallerService.shared.enableJIT(pid: pid)
                    }
                } catch {
                    // 若 DDI 缓存状态已过期或 debug_proxy 服务暂未出现，强制刷新一次 DDI 后重试
                    let ffi = error as? SideRemoteInstallerService.FFIError
                    let lowered = (ffi?.message ?? error.localizedDescription).lowercased()
                    let shouldRetry = ffi?.isInvalidService == true
                        || lowered.contains("debug_proxy")
                        || lowered.contains("servicenotfound")
                        || lowered.contains("service not found")
                    guard shouldRetry, let pairing else { throw error }
                    NSLog("[MultitaskJIT] ⚠️ debug_proxy 首次连接失败 (%@)，强制刷新 DDI 后重试一次", error.localizedDescription)
                    try await GnoixDeveloperDiskImageManager.shared.ensureMounted(pairing: pairing, force: true)
                    if isTXM && pid != getpid() {
                        try await SideRemoteInstallerService.shared.startTXMDebuggerSession(pid: pid)
                    } else {
                        try await SideRemoteInstallerService.shared.enableJIT(pid: pid)
                    }
                }
                await MainActor.run {
                    completion(true, nil)
                }
            } catch {
                await MainActor.run {
                    completion(false, error.localizedDescription)
                }
            }
        }
    }

    @objc(stopTXMDebuggerForPID:)
    public static func stopTXMDebugger(forPID pid: pid_t) {
        SideRemoteInstallerService.shared.stopTXMDebuggerSession(pid: pid)
    }
}

/// 外部共享链接 -> 宫格图标选择容器应用打开的原生弹窗视图
private struct GnoixOpenURLAppPickerSheet: View {
    let urlString: String
    let apps: [ContainerAppItem]
    let recommendedAppID: String?
    let onSelect: (ContainerAppItem) -> Void
    let onCancel: () -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 14), count: 4)

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // 顶部紧凑链接预览胶囊
                    HStack(spacing: 10) {
                        Image(systemName: "link.circle.fill")
                            .font(.title3)
                            .foregroundColor(.accentColor)
                        Text(urlString)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                    // 4 列纯图标宫格选择器
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(apps) { app in
                            Button {
                                onSelect(app)
                            } label: {
                                VStack(spacing: 7) {
                                    ZStack(alignment: .topTrailing) {
                                        if let icon = app.iconImage {
                                            Image(uiImage: icon)
                                                .resizable()
                                                .aspectRatio(contentMode: .fill)
                                                .frame(width: 58, height: 58)
                                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                        .stroke(app.id == recommendedAppID ? Color.accentColor : Color.primary.opacity(0.08),
                                                                lineWidth: app.id == recommendedAppID ? 2.0 : 0.5)
                                                )
                                                .shadow(color: Color.black.opacity(0.10), radius: 5, x: 0, y: 2)
                                        } else {
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .fill(Color(.secondarySystemGroupedBackground))
                                                .frame(width: 58, height: 58)
                                                .overlay(
                                                    Image(systemName: "app.fill")
                                                        .font(.title2)
                                                        .foregroundColor(.secondary)
                                                )
                                        }

                                        if app.id == recommendedAppID {
                                            Text("推荐")
                                                .font(.system(size: 9, weight: .bold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 2)
                                                .background(Color.accentColor)
                                                .foregroundColor(.white)
                                                .clipShape(Capsule())
                                                .offset(x: 6, y: -5)
                                        }
                                    }

                                    Text(app.name)
                                        .font(.caption.weight(app.id == recommendedAppID ? .semibold : .regular))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("选择容器应用打开")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
            }
        }
    }
}

public extension ProcessInfo {
    /// 精确判定当前真机硬件是否启用 TXM (Trusted Execution Monitor)，对齐 StikDebug ProcessInfo+TXM：
    /// - iOS < 26：无 TXM；
    /// - iOS 26：iPhone14,2+ / iPad14,5+ 启用 TXM（iPhone 13/SE3/老 iPad 等 A15 及以下仅需单次 vAttach+D 激活 CS_DEBUGGED）；
    /// - iOS 27+：除 iPad8,11 / iPad8,12 外均启用 TXM。
    var gnoixHasTXM: Bool {
        let majorVersion = operatingSystemVersion.majorVersion
        guard majorVersion >= 26 else { return false }

        var systemInfo = utsname()
        uname(&systemInfo)
        let hardware = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }

        if majorVersion >= 27 {
            return hardware != "iPad8,11" && hardware != "iPad8,12"
        }

        let parseVersion: (_ prefix: String) -> (Int, Int)? = { prefix in
            guard hardware.hasPrefix(prefix) else { return nil }
            let rest = hardware.dropFirst(prefix.count)
            let parts = rest.split(separator: ",", maxSplits: 1)
            guard parts.count == 2,
                  let hwMajor = Int(parts[0]),
                  let hwMinor = Int(parts[1]) else {
                return nil
            }
            return (hwMajor, hwMinor)
        }

        if let ver = parseVersion("iPad") {
            return ver >= (14, 5)
        }
        if let ver = parseVersion("iPhone") {
            return ver >= (14, 2)
        }
        return false
    }
}
