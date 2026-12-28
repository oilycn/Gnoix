//
//  GnoixCrossModuleEvents.swift
//  ModuleKit
//
//  跨模块协作只允许通过"通知 + 判据"进行，禁止直接引用彼此的类型。
//

import Foundation

public enum GnoixCrossModuleEvents {
    /// 请求小说模块接收书源数据
    public static let bookSourceImportRequested = Notification.Name("GnoixBookSourceImportRequested")

    /// 粗判：JSON 是否更像 Legado 书源（含 bookSourceUrl 字段）而非影视源
    public static func looksLikeBookSource(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        return text.contains("bookSourceUrl") || text.contains("bookSourceName")
    }

    /// 宿主即将执行覆盖更新，通知各动态插件停止后台保活/释放资源
    public static let hostWillPrepareForUpdate = Notification.Name("GnoixPrepareForHostUpdate")

    /// 请求宿主取消隐藏并切换到指定模块 Tab（userInfo: ["moduleID": String]）
    public static let switchToModuleTabRequested = Notification.Name("GnoixSwitchToModuleTabRequested")

    /// 媒体/音乐插件主动通知宿主刷新桌面 Widget 快照
    public static let widgetMusicSnapshotDirty = Notification.Name("GnoixWidgetMusicSnapshotDirty")
}
