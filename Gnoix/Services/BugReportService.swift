//
//  BugReportService.swift
//  Gnoix
//
//  一键 BUG 反馈与日志诊断上报服务：
//  支持结构化元数据提取、系统全息诊断、运行与崩溃日志打包，
//  统一上报到 Cloudflare Worker（由 Worker 写入 R2 并联动 Telegram）。
//  客户端不再持有任何 R2 / Telegram 密钥，详见 scripts/cloudflare/README.md。
//

import Foundation
import GnoixPluginKit
import UIKit

public struct BugReportPayload: Codable {
    public let reportId: String
    public let createdAt: String
    public let timestamp: Double
    public let category: String
    public let userDescription: String
    public let contact: String
    public let hasCrash: Bool
    public let lastCrashDetails: String?
    public let appInfo: AppMetaInfo
    public let deviceInfo: DeviceMetaInfo
    public let diagnosticSummary: String
    public let logs: String
    
    public struct AppMetaInfo: Codable {
        public let version: String
        public let build: String
        public let bundleId: String
        public let buildSHA256: String
    }
    
    public struct DeviceMetaInfo: Codable {
        public let systemName: String
        public let systemVersion: String
        public let model: String
        public let localizedModel: String
        public let isJailbroken: Bool
        public let isJITEnabled: Bool
        public let freeDiskSpace: String
        public let freeMemory: String
    }
}

public final class BugReportService {
    public static let shared = BugReportService()
    
    /// BUG 上报地址（Cloudflare Worker，见 scripts/cloudflare/README.md）
    private let reportEndpoint = URL(string: "https://backend.gnoix.com/api/bug-report")!
    
    private init() {}
    
    // MARK: - 生成唯一报告编号
    public static func generateReportID() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let timeStr = fmt.string(from: Date())
        let randomSuffix = String(UUID().uuidString.prefix(6)).uppercased()
        return "BUG-\(timeStr)-\(randomSuffix)"
    }
    
    // MARK: - 一键提报并直传 R2
    public func submitBugReport(
        category: String,
        description: String,
        contact: String = "",
        includeLogs: Bool = true
    ) async -> (success: Bool, reportId: String, message: String) {
        let reportId = Self.generateReportID()
        
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let buildNum = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        let bundleId = Bundle.main.bundleIdentifier ?? "cn.oily.Gnoix"
        let buildSHA = Bundle.main.infoDictionary?["GnoixBuildSHA256"] as? String ?? "unknown"
        
        let appMeta = BugReportPayload.AppMetaInfo(
            version: appVer,
            build: buildNum,
            bundleId: bundleId,
            buildSHA256: buildSHA
        )
        
        let deviceMeta = BugReportPayload.DeviceMetaInfo(
            systemName: UIDevice.current.systemName,
            systemVersion: UIDevice.current.systemVersion,
            model: resolveDeviceModel(),
            localizedModel: UIDevice.current.localizedModel,
            isJailbroken: checkIfJailbroken(),
            isJITEnabled: LCMachOHelper.isJITEnabled(),
            freeDiskSpace: getFreeDiskSpaceString(),
            freeMemory: getFreeMemoryString()
        )
        
        let logManager = SystemLogManager.shared
        let hasCrash = logManager.hasLastCrash
        let crashDetails = logManager.lastCrashDetails
        let multitaskSnapshot = await MainActor.run { self.buildMultitaskSnapshot() }
        let diagnosticSummary = multitaskSnapshot + "\n" + logManager.generateFullDiagnosticReport()
        let logsContent = includeLogs ? logManager.getExportText() : "（用户选择不附加完整日志）"
        
        let isoFormatter = ISO8601DateFormatter()
        let payload = BugReportPayload(
            reportId: reportId,
            createdAt: isoFormatter.string(from: Date()),
            timestamp: Date().timeIntervalSince1970,
            category: category,
            userDescription: description.trimmingCharacters(in: .whitespacesAndNewlines),
            contact: contact.trimmingCharacters(in: .whitespacesAndNewlines),
            hasCrash: hasCrash,
            lastCrashDetails: crashDetails,
            appInfo: appMeta,
            deviceInfo: deviceMeta,
            diagnosticSummary: diagnosticSummary,
            logs: logsContent
        )
        
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let jsonData = try? encoder.encode(payload) else {
            return (false, reportId, "序列化反馈数据失败")
        }
        
        // 上传至 Cloudflare Worker（Worker 负责写入 R2 并联动 Telegram）
        guard await uploadReport(jsonData) else {
            return (false, reportId, "上传失败，请检查网络连接后重试")
        }

        NSLog("[BugReport] ✅ 反馈已成功提交并归档: %@", reportId)
        return (true, reportId, "反馈已成功提交！报告编号: \(reportId)")
    }
    
    // MARK: - 上传至 Cloudflare Worker

    private func uploadReport(_ data: Data) async -> Bool {
        var request = URLRequest(url: reportEndpoint)
        request.httpMethod = "POST"
        request.httpBody = data
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                NSLog("[BugReport] ❌ 上报失败，HTTP %@", String(describing: (response as? HTTPURLResponse)?.statusCode))
                return false
            }
            return true
        } catch {
            NSLog("[BugReport] ❌ 上报异常: %@", error.localizedDescription)
            return false
        }
    }
    
    // MARK: - 系统与设备属性探针
    private func resolveDeviceModel() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machineMirror = Mirror(reflecting: systemInfo.machine)
        let identifier = machineMirror.children.reduce("") { identifier, element in
            guard let value = element.value as? Int8, value != 0 else { return identifier }
            return identifier + String(UnicodeScalar(UInt8(value)))
        }
        return identifier.isEmpty ? UIDevice.current.model : identifier
    }
    
    private func checkIfJailbroken() -> Bool {
        let testPaths = [
            "/Applications/Cydia.app",
            "/Library/MobileSubstrate/MobileSubstrate.dylib",
            "/bin/bash",
            "/usr/sbin/sshd",
            "/etc/apt",
            "/var/jb",
            "/private/var/jb"
        ]
        return testPaths.contains { FileManager.default.fileExists(atPath: $0) }
    }
    
    private func getFreeDiskSpaceString() -> String {
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
           let freeSize = attrs[.systemFreeSize] as? Int64 {
            let gb = Double(freeSize) / (1024.0 * 1024.0 * 1024.0)
            return String(format: "%.1f GB", gb)
        }
        return "未知"
    }
    
    private func getFreeMemoryString() -> String {
        var pageSize: vm_size_t = 0
        let hostPort = mach_host_self()
        var hostSize = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        var vmStats = vm_statistics64()
        
        host_page_size(hostPort, &pageSize)
        let ret = withUnsafeMutablePointer(to: &vmStats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(hostSize)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &hostSize)
            }
        }
        
        if ret == KERN_SUCCESS {
            let freeBytes = UInt64(vmStats.free_count) * UInt64(pageSize)
            let gb = Double(freeBytes) / (1024.0 * 1024.0 * 1024.0)
            return String(format: "%.2f GB", gb)
        }
        return "未知"
    }

    // MARK: - 实时多任务与容器状态快照
    @MainActor
    private func buildMultitaskSnapshot() -> String {
        let mgr = GnoixMultitaskManager.shared
        let windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first

        let orientationDesc: String = {
            guard let o = windowScene?.interfaceOrientation else { return "unknown" }
            switch o {
            case .portrait: return "portrait"
            case .portraitUpsideDown: return "portraitUpsideDown"
            case .landscapeLeft: return "landscapeLeft"
            case .landscapeRight: return "landscapeRight"
            default: return "unknown"
            }
        }()
        let bounds = windowScene?.coordinateSpace.bounds ?? UIScreen.main.bounds
        let maskDesc: String = {
            guard let mask = GnoixMultitaskOverlayController.shared.multitaskPreferredOrientationMask else {
                return "nil (跟随系统)"
            }
            return String(format: "0x%X", mask.rawValue)
        }()

        var lines: [String] = []
        lines.append("=== Gnoix 实时多任务与屏幕状态快照 ===")
        lines.append(String(format: "屏幕画布: %.0f×%.0f | 当前方向: %@ | 多任务方向锁掩码: %@",
                            bounds.width, bounds.height, orientationDesc, maskDesc))
        lines.append("多任务模式: \(mgr.preferMultitaskLaunch ? "启用" : "关闭") | 默认全屏: \(mgr.defaultLaunchFullscreen ? "是" : "否") | 侧边栏样式: \(mgr.sidebarStyle.rawValue) | 后台保活活跃: \(MultitaskBackgroundKeepAlive.shared.isActive ? "是" : "否")")
        lines.append("活跃会话数: \(mgr.sessions.count) | 焦点ID: \(mgr.focusedSessionID ?? "无") | PiP会话: \(mgr.activePiPSessionId ?? "无")")

        if !mgr.sessions.isEmpty {
            for (idx, s) in mgr.sessions.enumerated() {
                var flags: [String] = []
                if s.isRunning { flags.append("running") } else { flags.append("stopped") }
                if s.isLoading { flags.append("loading") }
                if s.isMaximized { flags.append("fullscreen") }
                if s.isMinimized { flags.append("minimized") }
                if s.isInPiP { flags.append("PiP") }
                if s.keepAliveInBackground { flags.append("keepAlive") }
                let errSuffix = s.errorMessage.map { " | err=\($0)" } ?? ""
                lines.append(String(format: "  [%d] %@ (%@) | scale=%.2f | [%@]%@",
                                    idx + 1, s.app.name, s.app.bundleId, s.scaleRatio,
                                    flags.joined(separator: ","), errSuffix))
            }
        }
        lines.append("======================================")
        return lines.joined(separator: "\n")
    }
}
