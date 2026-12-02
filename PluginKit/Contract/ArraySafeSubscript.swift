//
//  ArraySafeSubscript.swift
//  Core
//
//  通用安全下标（原定义在小说模块内，被视频模块隐式依赖）。
//  属于共享工具，归 Core。
//

import Foundation

public extension Array {
    /// 越界时返回 nil 而不是崩溃
    subscript(safe index: Int) -> Element? {
        return indices.contains(index) ? self[index] : nil
    }
}
