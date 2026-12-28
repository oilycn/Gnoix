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
            subtitle: "联网申请并立即注入；Wi‑Fi/热点推荐（Lockdown 免开 VPN）"
        ),
        .preFetchOnly: DisplayRepresentation(
            title: "第一步：仅联网预下载描述文件",
            subtitle: "5G 两段续签前段，保持蜂窝开启时执行"
        ),
        .injectOnly: DisplayRepresentation(
            title: "第二步：仅离线卡点注入描述文件",
            subtitle: "5G 两段续签后段，关闭蜂窝并等待 1 秒后执行"
        )
    ]
}

/// 苹果系统原生快捷指令后台一键续签 Intent (iOS 16+)
/// 作用：在系统「快捷指令」App 中出现该指令，点击或自动化触发时在后台静默运行，无需打开 App！
@available(iOS 16.0, *)
public struct AutoRenewAppsIntent: AppIntent {
    public static var title: LocalizedStringResource = "一键续签全部已安装应用"
    
    public static var description = IntentDescription(
        "在系统后台按归属账号静默续签全部已登录 Apple ID 的 7 天签名应用（含宿主），自动隔离多账号防串号浪费配额。支持 Wi‑Fi/热点一步续签，也支持分阶段实现 5G 免 Wi‑Fi 两段断网续签。"
    )
    
    /// 核心参数：设为 false，确保指令在后台完全静默执行，绝不跳转到 App 前台！
    public static var openAppWhenRun: Bool = false
    
    @Parameter(
        title: "执行阶段",
        description: "选择续签模式：默认完整一键续签；5G 纯蜂窝请分两步执行（预下载 → 关闭蜂窝等待 1 秒 → 离线注入 → 打开蜂窝）",
        default: .full
    )
    public var phase: RenewExecutionPhase

    @Parameter(
        title: "忽略阈值强制续签",
        description: "开启后忽略自动续签天数阈值，强制刷新全部 Apple ID 应用",
        default: false
    )
    public var forceRenew: Bool
    
    public static var parameterSummary: some ParameterSummary {
        Summary("使用 \(\.$phase) 续签全部已安装应用") {
            \.$forceRenew
        }
    }
    
    public init() {
        self.phase = .full
        self.forceRenew = false
    }
    
    public init(phase: RenewExecutionPhase, forceRenew: Bool = false) {
        self.phase = phase
        self.forceRenew = forceRenew
    }
    
    public func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let (_, message, _) = await AutoSignManager.shared.renewAllManagedAppsInBackground(
            phase: phase,
            isManual: false,
            manualForce: forceRenew
        )
        return .result(value: message, dialog: IntentDialog(stringLiteral: message))
    }
}

/// 查询当前 Gnoix 证书剩余天数、配对模式与本机通道状态，供快捷指令条件判断或推送通知
@available(iOS 16.0, *)
public struct CheckAutoSignStatusIntent: AppIntent {
    public static var title: LocalizedStringResource = "查看签名与证书状态"

    public static var description = IntentDescription(
        "返回 Gnoix 宿主与在管应用的最短剩余天数、当前配对模式及本机通道状态，适合在快捷指令自动化中做条件判断。"
    )

    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let summary = await MainActor.run { () -> String in
            let manager = AutoSignManager.shared
            manager.ensureAccountsHydratedForBackgroundUse()
            manager.refreshCertInfo()
            let pairing = manager.pairingFile
            let pairingText: String
            if manager.pairingCredentialRejected {
                pairingText = "已失效"
            } else {
                switch LoopbackVPNManager.pairingChannelMode(pairing) {
                case .dual: pairingText = "双协议"
                case .lockdownOnly: pairingText = "Lockdown"
                case .remoteOnly: pairingText = "RemotePairing"
                case .none: pairingText = "未导入"
                }
            }
            let channel = LoopbackVPNManager.shared.assessInstallChannel(for: pairing)
            let channelText = channel.ready ? channel.label : "未就绪"

            let hostCert = SigningEngine.shared.inspectHostEmbeddedCertificate() ?? manager.certInfo
            let hostLine: String
            if hostCert.expirationDate == nil {
                hostLine = "宿主：未配置"
            } else if hostCert.status == .expired {
                hostLine = "宿主：已过期"
            } else {
                hostLine = "宿主：剩余 \(hostCert.daysRemaining) 天"
            }

            let appleIDApps = manager.sideloadedApps.filter {
                !$0.isHostApp && !$0.isInactive && manager.signingRoute(for: $0) == .appleID
            }
            var lines = [hostLine]
            if let shortest = appleIDApps.min(by: { $0.daysRemaining < $1.daysRemaining }) {
                lines.append("在管应用：\(appleIDApps.count) 个（最短《\(shortest.appName)》\(shortest.daysRemaining) 天）")
            }
            lines.append("配对：\(pairingText)")
            lines.append("本机通道：\(channelText)")
            return lines.joined(separator: "\n")
        }
        return .result(value: summary, dialog: IntentDialog(stringLiteral: summary))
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
        AppShortcut(
            intent: CheckAutoSignStatusIntent(),
            phrases: [
                "查看 \(.applicationName) 证书状态",
                "\(.applicationName) 签名状态"
            ],
            shortTitle: "查看签名状态",
            systemImageName: "checkmark.shield"
        )
        AppShortcut(
            intent: GnoixMusicPlayIntent(),
            phrases: [
                "使用 \(.applicationName) 播放音乐",
                "\(.applicationName) 播放音乐",
                "播放 \(.applicationName) 音乐"
            ],
            shortTitle: "播放音乐",
            systemImageName: "music.note"
        )
    }
    
    public static var shortcutTileColor: ShortcutTileColor {
        .blue
    }
}
