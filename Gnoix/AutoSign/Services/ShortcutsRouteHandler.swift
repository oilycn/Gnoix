import Foundation
import UserNotifications

/// 快捷指令 (Shortcuts) URL Scheme 路由分发器
public final class ShortcutsRouteHandler {
    public static let shared = ShortcutsRouteHandler()
    
    public enum Action {
        case renew(force: Bool, phase: RenewExecutionPhase)
        case status
        case unknown(String)
    }
    
    private init() {}
    
    /// 解析传入的 URL
    /// 支持格式:
    /// - wftv://autosign/renew?force=false
    /// - wftv://autosign/renew?force=true
    /// - gnoix://autosign/renew?secret=<shortcutsSecretKey>（配置了快捷指令安全密钥时必填）
    /// - wftv://autosign/status
    public func parse(url: URL) -> Action? {
        guard let scheme = url.scheme?.lowercased(), scheme == "gnoix" || scheme == "wftv" else { return nil }
        
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        let fullRoute = "\(host)\(path)"
        
        if fullRoute.contains("autosign/renew") || host == "renew" {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            // URL Scheme 鉴权：config 配置了 shortcutsSecretKey 时，续签请求必须携带一致的 secret 参数，
            // 防止任意 App / 网页通过 gnoix://autosign/renew 未授权触发续签；
            // 未配置（默认空）时保持旧行为放行，避免存量快捷指令失效，仅打一条提示日志。
            let expectedSecret = AutoSignConfig.loadCurrent().shortcutsSecretKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if expectedSecret.isEmpty {
                NSLog("[ShortcutsRoute] ⚠️ 未配置快捷指令安全密钥（shortcutsSecretKey），URL 续签未启用鉴权")
            } else {
                let providedSecret = components?.queryItems?.first(where: { $0.name.lowercased() == "secret" })?.value ?? ""
                guard providedSecret == expectedSecret else {
                    NSLog("[ShortcutsRoute] ⛔ URL 续签被拒绝：secret 参数缺失或不匹配")
                    return nil
                }
            }
            let forceParam = components?.queryItems?.first(where: { $0.name.lowercased() == "force" })?.value
            let force = (forceParam?.lowercased() == "true" || forceParam == "1")
            let phaseParam = components?.queryItems?.first(where: { $0.name.lowercased() == "phase" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
            let phase: RenewExecutionPhase
            switch phaseParam?.lowercased() {
            case "prefetchonly", "prefetch":
                phase = .preFetchOnly
            case "injectonly", "inject":
                phase = .injectOnly
            default:
                phase = .full
            }
            return .renew(force: force, phase: phase)
        } else if fullRoute.contains("autosign/status") || host == "status" {
            return .status
        }
        
        return .unknown(fullRoute)
    }
    
    /// 发送本地通知
    public func sendLocalNotification(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    guard granted else { return }
                    self.postNotification(title: title, body: body)
                }
            } else if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
                self.postNotification(title: title, body: body)
            }
        }
    }
    
    private func postNotification(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.1, repeats: false)
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: trigger)
        center.add(request) { error in
            if let error = error {
                NSLog("[Notification] 发送本地通知失败: %@", error.localizedDescription)
            }
        }
    }
}
