import Foundation
import UserNotifications

/// 快捷指令 (Shortcuts) URL Scheme 路由分发器
public final class ShortcutsRouteHandler {
    public static let shared = ShortcutsRouteHandler()
    
    public enum Action {
        case renew(force: Bool)
        case status
        case unknown(String)
    }
    
    private init() {}
    
    /// 解析传入的 URL
    /// 支持格式:
    /// - wftv://autosign/renew?force=false
    /// - wftv://autosign/renew?force=true
    /// - wftv://autosign/status
    public func parse(url: URL) -> Action? {
        guard let scheme = url.scheme?.lowercased(), scheme == "gnoix" || scheme == "wftv" else { return nil }
        
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        let fullRoute = "\(host)\(path)"
        
        if fullRoute.contains("autosign/renew") || host == "renew" {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let forceParam = components?.queryItems?.first(where: { $0.name.lowercased() == "force" })?.value
            let force = (forceParam?.lowercased() == "true" || forceParam == "1")
            return .renew(force: force)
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
