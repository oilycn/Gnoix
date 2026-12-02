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
}
