import Foundation
import UIKit
import Darwin

/// 蜂窝移动数据开关控制与卡点调度服务 (实验性)
/// 双轨执行：
/// 1. TrollStore / 提权环境：直接通过 CoreTelephony 私有 C 函数原生静默开关蜂窝网络
/// 2. 普通个人证书自签沙盒环境：因受系统 CommCenter 沙盒鉴权限制，自动唤起 Shortcuts (TurnOffData / TurnOnData) 进行系统级调度
public final class CellularDataToggleService {
    public static let shared = CellularDataToggleService()
    
    private typealias CTServerConnectionCreateFunc = @convention(c) (CFAllocator?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> OpaquePointer?
    private typealias CTServerConnectionSetCellularDataIsEnabledFunc = @convention(c) (OpaquePointer?, Bool) -> Int32
    
    private var ctConnection: OpaquePointer?
    private var setCellularDataFunc: CTServerConnectionSetCellularDataIsEnabledFunc?
    public private(set) var isPrivateAPIAvailable: Bool = false
    
    private init() {
        setupPrivateCoreTelephony()
    }
    
    private func setupPrivateCoreTelephony() {
        guard let handle = dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_NOW) else {
            return
        }
        
        if let createSym = dlsym(handle, "_CTServerConnectionCreate"),
           let setSym = dlsym(handle, "_CTServerConnectionSetCellularDataIsEnabled") {
            let createFunc = unsafeBitCast(createSym, to: CTServerConnectionCreateFunc.self)
            self.setCellularDataFunc = unsafeBitCast(setSym, to: CTServerConnectionSetCellularDataIsEnabledFunc.self)
            self.ctConnection = createFunc(kCFAllocatorDefault, nil, nil)
            self.isPrivateAPIAvailable = (self.ctConnection != nil && self.setCellularDataFunc != nil)
            if self.isPrivateAPIAvailable {
                NSLog("[CellularToggle] ✅ 已动态就绪 CoreTelephony 私有底层控制句柄")
            }
        }
    }
    
    /// 尝试切换蜂窝数据状态 (优先底层私有 API，若被沙盒拦截则回退至快捷指令调度)
    @discardableResult
    public func setCellularDataEnabled(_ enabled: Bool) async -> Bool {
        // 1. 优先尝试 TrollStore / 提权私有底层 API
        if isPrivateAPIAvailable, let conn = ctConnection, let setFunc = setCellularDataFunc {
            let status = setFunc(conn, enabled)
            if status == 0 {
                NSLog("[CellularToggle] ✅ 底层私有 CoreTelephony 成功原生切换蜂窝数据: %@", enabled ? "开启" : "关闭")
                return true
            } else {
                NSLog("[CellularToggle] ⚠️ 私有 API 执行返回状态码: %d (普通自签沙盒缺少 CommCenter 特权凭证)", status)
            }
        }
        
        // 2. 普通沙盒环境：通过 Shortcuts URL Scheme 调度系统级快捷指令 (对齐 SideStore 方案)
        let shortcutName = enabled ? "TurnOnData" : "TurnOffData"
        let encodedName = shortcutName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? shortcutName
        guard let url = URL(string: "shortcuts://run-shortcut?name=\(encodedName)") else {
            return false
        }
        
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                NSLog("[CellularToggle] 📲 正在向系统发起快捷指令调用: %@ (URL: %@)", shortcutName, url.absoluteString)
                UIApplication.shared.open(url, options: [:]) { success in
                    NSLog("[CellularToggle] 📲 调度系统快捷指令 [%@]: %@", shortcutName, success ? "唤起成功" : "唤起失败")
                    continuation.resume(returning: success)
                }
            }
        }
    }
    
    /// 执行内置蜂窝卡点切换周期 (专门用于在断开蜂窝毫秒级缝隙中建立配对握手)
    /// - Parameter handshakeAction: 处于网络切换空隙时执行的本地通道握手闭包
    public func performCellularGlitchHandshake(handshakeAction: @escaping () async throws -> Void) async throws {
        NSLog("[CellularToggle] ⚡️ 开始执行蜂窝网络卡点握手时序 (Glitch Protocol)...")
        await MainActor.run {
            AutoSignManager.shared.statusMessage = "📱 正在执行蜂窝网络卡点断网 (调度 TurnOffData)..."
        }
        
        // 1. 关闭蜂窝网络 (让系统断开蜂窝默认路由，强制将流量焦点回弹至本地 utun 虚拟网卡)
        _ = await setCellularDataEnabled(false)
        
        // 2. 毫秒级等待：给 iOS 内核留出网络接口状态调度与套接字重置的时间差 (约 1.2 秒)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        
        var handshakeError: Error? = nil
        do {
            // 3. 趁着本地端口监听尚未被彻底关停的短暂时间窗，迅速建立本地握手
            NSLog("[CellularToggle] 🔗 正在趁网络状态切换缝隙建立本地回环配对握手...")
            await MainActor.run {
                AutoSignManager.shared.statusMessage = "⚡️ 正在网络切换缝隙中建立本地回环配对握手..."
            }
            try await handshakeAction()
            NSLog("[CellularToggle] 🎉 本地回环配对握手成功捕获！")
        } catch {
            handshakeError = error
            NSLog("[CellularToggle] ⚠️ 卡点握手未成功: %@", error.localizedDescription)
        }
        
        // 4. 无论握手是否成功，必须立即重新开启蜂窝网络，恢复公网通信！
        NSLog("[CellularToggle] 🌐 正在重新开启蜂窝网络以恢复外网连接...")
        await MainActor.run {
            AutoSignManager.shared.statusMessage = "🌐 正在恢复蜂窝网络连接 (调度 TurnOnData)..."
        }
        _ = await setCellularDataEnabled(true)
        
        // 给蜂窝网络重连留出 1.5 秒稳定时间
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        
        if let err = handshakeError {
            throw err
        }
    }
}
