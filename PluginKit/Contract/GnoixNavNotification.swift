import SwiftUI
import UIKit

// MARK: - 统一导航通知中心 (用于 iPad 顶栏操作按钮与各个子页面解耦通信)
public struct GnoixNavNotification {
    public static let containerOpenMarket = Notification.Name("GnoixNav_ContainerOpenMarket")
    public static let containerOpenWizard = Notification.Name("GnoixNav_ContainerOpenWizard")
    public static let containerOpenSettings = Notification.Name("GnoixNav_ContainerOpenSettings")
    public static let containerImportLocalIPA = Notification.Name("GnoixNav_ContainerImportLocalIPA")
    public static let containerScanSandbox = Notification.Name("GnoixNav_ContainerScanSandbox")
    public static let containerInstallFromURL = Notification.Name("GnoixNav_ContainerInstallFromURL")
    
    public static let videoToggleSidebar = Notification.Name("GnoixNav_VideoToggleSidebar")
    public static let videoToggleSection = Notification.Name("GnoixNav_VideoToggleSection")
    public static let videoOpenSourcePicker = Notification.Name("GnoixNav_VideoOpenSourcePicker")
}
