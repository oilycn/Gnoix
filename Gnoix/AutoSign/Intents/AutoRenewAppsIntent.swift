import AppIntents
import Foundation

/// 续签执行阶段枚举 (支持快捷指令参数化筛选)
@available(iOS 16.0, *)
public enum RenewExecutionPhase: String, AppEnum, Sendable {
    case full = "full"
    case preFetchOnly = "preFetchOnly"
    case injectOnly = "injectOnly"
    
    public static var typeDisplayRepresentation: TypeDisplayRepresentation = "续签阶段"
    
    public static var caseDisplayRepresentations: [RenewExecutionPhase: DisplayRepresentation] = [
        .full: DisplayRepresentation(
            title: "完整一键续签 (默认)",
            subtitle: "联网申请并自动注入，适合 Wi-Fi 或常规使用"
        ),
        .preFetchOnly: DisplayRepresentation(
            title: "第一步：仅联网预下载描述文件",
            subtitle: "免 Wi-Fi 续签前段，保持蜂窝流量开启时使用"
        ),
        .injectOnly: DisplayRepresentation(
            title: "第二步：仅离线卡点注入描述文件",
            subtitle: "免 Wi-Fi 续签后段，在关闭蜂窝流量后断网注入"
        )
    ]
}

/// 苹果系统原生快捷指令后台一键续签 Intent (iOS 16+)
/// 作用：在系统「快捷指令」App 中出现该指令，点击或自动化触发时在后台静默运行，无需打开 App！
@available(iOS 16.0, *)
public struct AutoRenewAppsIntent: AppIntent {
    public static var title: LocalizedStringResource = "一键续签全部已安装应用"
    
    public static var description = IntentDescription(
        "在系统后台直接静默刷新并续签全部已安装应用的证书，延长 7 天有效期。支持筛选阶段实现免 Wi-Fi 全自动断网卡点续签。"
    )
    
    /// 核心参数：设为 false，确保指令在后台完全静默执行，绝不跳转到 App 前台！
    public static var openAppWhenRun: Bool = false
    
    @Parameter(
        title: "执行阶段",
        description: "选择续签模式：默认完整一键续签；可切换为第一步（联网预下载）或第二步（离线断网注入）",
        default: .full
    )
    public var phase: RenewExecutionPhase
    
    public static var parameterSummary: some ParameterSummary {
        Summary("使用 \(\.$phase) 续签全部已安装应用")
    }
    
    public init() {
        self.phase = .full
    }
    
    public init(phase: RenewExecutionPhase) {
        self.phase = phase
    }
    
    public func perform() async throws -> some IntentResult & ProvidesDialog {
        let (success, message, count) = await AutoSignManager.shared.renewAllManagedAppsInBackground(phase: phase)
        
        let dialogText: String
        if success {
            switch phase {
            case .full:
                dialogText = count > 1 
                    ? "已在后台成功续签 \(count) 个应用！有效期已延长 7 天。" 
                    : "已在后台成功续签！有效期已延长 7 天。"
            case .preFetchOnly:
                dialogText = "已成功为 \(count) 个应用联网预下载最新 7 天描述文件！请关闭蜂窝数据后继续执行第二步。"
            case .injectOnly:
                dialogText = "🎉 已成功趁隙将 7 天描述文件注入 \(count) 个应用！可重新恢复蜂窝数据。"
            }
        } else {
            dialogText = message
        }
        
        return .result(dialog: IntentDialog(stringLiteral: dialogText))
    }
}

/// 快捷指令系统级注册器：
/// 让系统的「快捷指令」App 自动识别并在 App 列表/搜索中出现《Gnoix》及其快捷操作
@available(iOS 16.0, *)
public struct AutoSignShortcutsProvider: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AutoRenewAppsIntent(),
            phrases: [
                "使用 \(.applicationName) 续签全部应用",
                "\(.applicationName) 一键续签",
                "续签 \(.applicationName) 已安装应用",
                "一键续签全部应用 \(.applicationName)"
            ],
            shortTitle: "一键续签全部应用",
            systemImageName: "arrow.triangle.2.circlepath"
        )
    }
    
    public static var shortcutTileColor: ShortcutTileColor {
        .blue
    }
}
