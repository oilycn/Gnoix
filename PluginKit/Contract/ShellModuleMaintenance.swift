//
//  ShellModuleMaintenance.swift
//  ModuleKit / Shell
//
//  外壳需要"代模块做某些系统级动作"时的通用通道：
//  - 屏幕方向：播放器全屏时想锁横屏，但外壳不能 import 播放器
//  - 内存警告：模块可能持有缓存，外壳统一广播
//
//  模块在激活时把自己的意图注册进来，外壳只认协议。
//

import Foundation
import UIKit

// MARK: - 屏幕方向仲裁

/// 模块对屏幕方向的诉求。默认返回 nil 表示"无意见"。
@MainActor
public protocol GnoixOrientationProviding: AnyObject {
    /// 当前希望的方向；返回 nil 表示交还给外壳默认策略
    var preferredInterfaceOrientations: UIInterfaceOrientationMask? { get }
}

@MainActor
public final class ShellOrientationArbiter {
    public static let shared = ShellOrientationArbiter()

    /// 按优先级排列的方向提供者（后注册的优先）
    private var providers: [GnoixOrientationProviding] = []

    private init() {}

    public func register(_ provider: GnoixOrientationProviding) {
        providers.removeAll { $0 === provider }
        providers.append(provider)
    }

    public func unregister(_ provider: GnoixOrientationProviding) {
        providers.removeAll { $0 === provider }
    }

    /// 取第一个有明确诉求的方向；都没有则返回 nil
    public func resolvedOrientation() -> UIInterfaceOrientationMask? {
        for provider in providers.reversed() {
            if let mask = provider.preferredInterfaceOrientations {
                return mask
            }
        }
        return nil
    }
}

// MARK: - 内存警告广播

/// 模块可声明"内存紧张时我需要释放缓存"
public protocol GnoixMemoryPressureHandling: AnyObject {
    func handleMemoryPressure()
}

public final class ShellMemoryPressureCenter {
    public static let shared = ShellMemoryPressureCenter()

    private var handlers: [GnoixMemoryPressureHandling] = []
    private let lock = NSLock()

    private init() {}

    public func register(_ handler: GnoixMemoryPressureHandling) {
        lock.lock(); defer { lock.unlock() }
        handlers.removeAll { $0 === handler }
        handlers.append(handler)
    }

    public func unregister(_ handler: GnoixMemoryPressureHandling) {
        lock.lock(); defer { lock.unlock() }
        handlers.removeAll { $0 === handler }
    }

    public func broadcast() {
        lock.lock()
        let snapshot = handlers
        lock.unlock()
        snapshot.forEach { $0.handleMemoryPressure() }
    }
}
