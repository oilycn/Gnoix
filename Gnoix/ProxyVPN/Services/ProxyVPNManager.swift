import Foundation
import Combine
import NetworkExtension

/// Gnoix 内置网络代理（VPN）总控管理器。
///
/// 负责：订阅/节点/规则/设置的本地加密读写、基于当前单节点动态生成低内存 sing-box 配置、
/// 启动/停止 `GnoixProxyTunnel.appex`、通过 IPC 查询脱敏日志与运行内存、
/// 以及与 `BuiltInLoopbackVPNManager` / OTA 更新的互斥断开保护。
@MainActor
public final class ProxyVPNManager: ObservableObject {
    public static let shared = ProxyVPNManager()

    @Published public private(set) var subscriptions: [ProxySubscription] = []
    @Published public private(set) var nodes: [ProxyNode] = []
    @Published public private(set) var rules: [ProxyRule] = []
    @Published public var settings: ProxySettings = ProxySettings()

    @Published public private(set) var connectionStatus: NEVPNStatus = .disconnected
    @Published public private(set) var isEnabled: Bool = false
    @Published public private(set) var isBusy: Bool = false
    @Published public private(set) var isTestingLatency: Bool = false
    @Published public private(set) var testingNodeIDs: Set<String> = []
    @Published public private(set) var isUpdatingSubscription: Bool = false
    @Published public private(set) var lastError: String? = nil
    @Published public private(set) var importBannerMessage: String? = nil
    @Published public private(set) var liveSnapshot: ProxyIPCStatusSnapshot? = nil
    @Published public private(set) var logs: [String] = []

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    private var pollTimer: Timer?
    private var telemetryObserverCount: Int = 0
    private var isRefreshingTelemetry: Bool = false
    private var isRefreshingVPNStatus: Bool = false
    /// 生命周期代际：每次启动/停止自增，用于丢弃旧连接遗留的异步断开错误回调
    private var lifecycleGeneration: Int = 0
    /// 主动断开期间置位，避免系统对正常 stop 返回的校验错误被展示为“开启失败”
    private var suppressDisconnectError: Bool = false
    /// 持久化在 GnoixVault 中的 Clash API 本机鉴权密钥：避免重启主 App 后密钥变化导致配置重复写入与隧道不一致。
    private let clashAPISecret: String = {
        let purpose = "proxy.vpn.clash_secret.v1"
        if let data = GnoixVault.shared.read(purpose: purpose),
           let saved = String(data: data, encoding: .utf8),
           !saved.isEmpty {
            return saved
        }
        let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        if let data = generated.data(using: .utf8) {
            try? GnoixVault.shared.store(purpose: purpose, data: data)
        }
        return generated
    }()
    /// 用户取消测速标志（第一延迟逐节点探测，第二延迟逐节点 IPC 请求时检查）
    private var latencyTestCancelRequested: Bool = false
    /// 连接建立/切换过程中收到的节点、模式、规则变更：连上后立即补发一次热重载
    private var pendingRuntimeReload: Bool = false
    /// 运行期热切换 worker：同一时刻只允许一个配置应用流程，期间的新请求合并为下一轮
    private var isRuntimeReloadRunning: Bool = false
    private var runtimeReloadRequestedAgain: Bool = false
    private var pendingFullReloadRequest: Bool = false
    /// 完整热载（关闭旧实例再加载新配置）IPC 超时；超时后自动重启隧道无缝接管
    private let reloadIPCTimeout: TimeInterval = 12.0

    private init() {
        let storage = ProxyStorage.shared
        self.subscriptions = storage.loadSubscriptions()
        self.nodes = storage.loadNodes()
        self.rules = storage.loadRules()
        self.settings = storage.loadSettings()

        ProxyVPNEligibility.shared.refresh()
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleStatusChange()
            }
        }
        refreshVPNStatus()
    }

    public var selectedNode: ProxyNode? {
        if let id = settings.selectedNodeID,
           let matched = nodes.first(where: { $0.id == id }) {
            return matched
        }
        return nodes.first
    }

    public var statusDisplayText: String {
        if isBusy { return "正在切换..." }
        switch connectionStatus {
        case .connected:
            return settings.mode == .loopback ? "仅回环已连接" : "已连接"
        case .connecting: return "连接中..."
        case .reasserting: return "重连中..."
        case .disconnecting: return "断开中..."
        case .disconnected, .invalid:
            return "未连接"
        @unknown default:
            return "未知状态"
        }
    }

    // MARK: - VPN 控制

    public func setEnabled(_ enabled: Bool) async {
        if enabled {
            await start()
        } else {
            await stop()
        }
    }

    /// 供「自签 / 多开 / 快捷开关」一键切换：有节点按当前模式连接（代理+回环），无节点自动以「仅回环」模式开启 10.7.0.1。
    public func toggleUnifiedQuick() async {
        if isEnabled {
            await stop()
            return
        }
        if settings.mode != .direct && settings.mode != .loopback && selectedNode == nil {
            settings.mode = .loopback
            saveSettings()
        }
        await start()
    }

    /// 供自签 / 多开 / 服务链路体检调用：若任何模式（规则/全局/直连/仅回环）已开启，则 10.7.0.1 已可用；
    /// 若未开启，则切至「仅回环」并启动，避免断开或覆盖用户原本的代理状态。
    public func startLoopbackOnlyIfNeeded() async {
        if isEnabled {
            LoopbackVPNManager.shared.refreshStatus()
            return
        }
        settings.mode = .loopback
        saveSettings()
        await start()
    }

    public func start() async {
        let eligibility = ProxyVPNEligibility.shared
        eligibility.refresh()
        guard eligibility.isAvailable else {
            lastError = eligibility.unavailableReason ?? "当前签名不支持内置 VPN"
            return
        }

        // 串行化 VPN 生命周期：若上一次连接/断开仍在收尾，先等待其完成，避免在 .disconnecting
        // 阶段重复调用 startVPNTunnel 触发系统「VPN 会话失败（内部错误）」
        await acquireLifecycleBusy()
        defer { isBusy = false }

        lastError = nil
        suppressDisconnectError = false
        lifecycleGeneration &+= 1
        let currentGeneration = lifecycleGeneration

        if settings.selectedNodeID == nil, let first = nodes.first {
            settings.selectedNodeID = first.id
            saveSettings()
        }
        if settings.mode != .direct && settings.mode != .loopback && selectedNode == nil {
            lastError = "请先导入订阅或添加至少一个节点（或切换至「仅回环」模式）"
            return
        }

        do {
            let configJSON: String
            let displayNodeName: String
            if settings.mode == .loopback {
                configJSON = ""
                displayNodeName = "仅本地回环 (10.7.0.1)"
            } else {
                configJSON = try SingBoxConfigGenerator.generateConfigJSON(
                    node: selectedNode,
                    settings: settings,
                    rules: rules,
                    allNodes: nodes,
                    clashAPISecret: clashAPISecret
                )
                displayNodeName = selectedNode?.name ?? (settings.mode == .direct ? "直连模式" : "未选择节点")
            }

            // 若系统已在上一次停止/重载中处于收尾状态，先等待会话真正落到 disconnected
            let initialManagers = try await Self.loadAllManagers()
            if let existing = matchManager(in: initialManagers) {
                let existingStatus = existing.connection.status
                if existingStatus == .connected || existingStatus == .connecting || existingStatus == .reasserting {
                    self.manager = existing
                    applyStatus(existingStatus)
                    if existingStatus == .connected {
                        flushPendingRuntimeReloadIfNeeded()
                    }
                    return
                }
                if existingStatus == .disconnecting {
                    self.manager = existing
                    applyStatus(existingStatus)
                    await waitForTunnelToSettle(timeout: 3.0)
                }
            }

            // 针对网络扩展守护进程偶发的瞬时内部错误及首次创建配置的激活延迟做一次安全重试
            var lastAttemptError: Error?
            // 首次尝试复用上面已加载的 manager 列表，避免重复跨进程 loadAll；仅重试时重新加载
            var cachedManagers: [NETunnelProviderManager]? = initialManagers
            for attempt in 1...2 {
                do {
                    let managers: [NETunnelProviderManager]
                    if let cached = cachedManagers {
                        managers = cached
                        cachedManagers = nil
                    } else {
                        managers = try await Self.loadAllManagers()
                    }
                    // 清理历史遗留的独立回环配置，确保系统「VPN 与设备管理」中只保留唯一一个 Gnoix VPN
                    await removeLegacyLoopbackManagersIfPresent(in: managers)

                    let matched = matchManager(in: managers)
                    let wasNewlyCreated = (matched == nil)
                    let mgr = matched ?? NETunnelProviderManager()
                    let wasPreviouslyEnabled = mgr.isEnabled
                    if mgr.connection.status == .disconnecting {
                        self.manager = mgr
                        applyStatus(mgr.connection.status)
                        await waitForTunnelToSettle(timeout: 3.0)
                    }
                    let proto = (mgr.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
                    let extID = eligibility.extensionBundleIdentifier
                    let desiredServerAddress = settings.mode == .loopback ? "10.7.0.1" : "Gnoix"

                    var providerConfig: [String: Any] = [
                        "role": ProxySharedConstants.providerRole,
                        ProxySharedConstants.providerConfigModeKey: settings.mode.rawValue,
                        ProxySharedConstants.providerConfigNodeNameKey: displayNodeName
                    ]
                    if !configJSON.isEmpty {
                        providerConfig[ProxySharedConstants.providerConfigJSONKey] = configJSON
                    }
                    if let groupID = eligibility.resolvedAppGroupID {
                        providerConfig[ProxySharedConstants.providerConfigAppGroupKey] = groupID
                    }

                    // 已激活且配置完全一致时跳过 savePreferences/reloadAll/loadPreferences 多次跨进程往返；
                    // 仅配置变化或首次激活时才写偏好并等待系统激活。
                    let existingProto = mgr.protocolConfiguration as? NETunnelProviderProtocol
                    let configUnchanged: Bool = {
                        guard !wasNewlyCreated,
                              wasPreviouslyEnabled,
                              let existingProto,
                              existingProto.providerBundleIdentifier == extID,
                              existingProto.serverAddress == desiredServerAddress,
                              mgr.localizedDescription == ProxySharedConstants.vpnDisplayName,
                              !mgr.isOnDemandEnabled,
                              let oldProviderConfig = existingProto.providerConfiguration else {
                            return false
                        }
                        return NSDictionary(dictionary: oldProviderConfig)
                            .isEqual(NSDictionary(dictionary: providerConfig))
                    }()

                    let activeMgr: NETunnelProviderManager
                    if configUnchanged {
                        self.manager = mgr
                        activeMgr = mgr
                    } else {
                        proto.providerBundleIdentifier = extID
                        proto.serverAddress = desiredServerAddress
                        proto.providerConfiguration = providerConfig
                        mgr.protocolConfiguration = proto
                        mgr.localizedDescription = ProxySharedConstants.vpnDisplayName
                        mgr.isEnabled = true
                        mgr.isOnDemandEnabled = false

                        do {
                            try await Self.savePreferences(mgr)
                        } catch {
                            let nsErr = error as NSError
                            if nsErr.domain == NEVPNErrorDomain,
                               nsErr.code == NEVPNError.configurationReadWriteFailed.rawValue
                               || nsErr.code == NEVPNError.configurationDisabled.rawValue {
                                throw NSError(domain: "ProxyVPNManager", code: nsErr.code, userInfo: [
                                    NSLocalizedDescriptionKey: "未授予 VPN 配置权限，请在系统弹窗中点击“允许”后再试"
                                ])
                            }
                            throw error
                        }

                        if wasNewlyCreated || !wasPreviouslyEnabled {
                            // 保存后重新从系统加载 manager，避免首次创建/刚激活配置时复用过期 session 报内部错误
                            let reloadedManagers = (try? await Self.loadAllManagers()) ?? []
                            let reloadedMgr = matchManager(in: reloadedManagers) ?? mgr
                            try? await Self.loadPreferences(reloadedMgr)
                            self.manager = reloadedMgr
                            activeMgr = reloadedMgr
                            try? await Task.sleep(nanoseconds: 350_000_000)
                        } else {
                            // 已激活过的既有配置只更新偏好，不重复 loadAll/激活等待
                            try? await Self.loadPreferences(mgr)
                            self.manager = mgr
                            activeMgr = mgr
                        }
                    }

                    var wroteToAppGroup = false
                    if let groupID = eligibility.resolvedAppGroupID, !configJSON.isEmpty {
                        wroteToAppGroup = writeActiveConfigToAppGroup(configJSON, groupID: groupID)
                    }

                    var startOptions: [String: NSObject] = [
                        ProxySharedConstants.providerConfigModeKey: settings.mode.rawValue as NSString,
                        ProxySharedConstants.providerConfigNodeNameKey: displayNodeName as NSString
                    ]
                    // 已成功写入 App Group 时不再在 startOptions 中重复携带大体积 configJSON，降低跨进程内存拷贝。
                    if !wroteToAppGroup && !configJSON.isEmpty {
                        startOptions[ProxySharedConstants.providerConfigJSONKey] = configJSON as NSString
                    }
                    try activeMgr.connection.startVPNTunnel(options: startOptions)
                    applyStatus(activeMgr.connection.status)

                    let startupOutcome = await waitForStartupOutcome(manager: activeMgr, timeout: 6.0)
                    switch startupOutcome {
                    case .connected:
                        LoopbackVPNManager.shared.refreshStatus()
                        flushPendingRuntimeReloadIfNeeded()
                        return
                    case .stillConnecting:
                        LoopbackVPNManager.shared.refreshStatus()
                        return
                    case .failed(let asyncErr):
                        throw asyncErr ?? NSError(domain: "GnoixProxyTunnel", code: -1, userInfo: [
                            NSLocalizedDescriptionKey: "VPN 会话未能完成启动，请重试"
                        ])
                    }
                } catch {
                    lastAttemptError = error
                    let nsErr = error as NSError
                    let isPermissionDenied = (nsErr.domain == "ProxyVPNManager")
                        || (nsErr.domain == NEVPNErrorDomain && nsErr.code == NEVPNError.configurationReadWriteFailed.rawValue)
                    guard !isPermissionDenied,
                          attempt == 1,
                          lifecycleGeneration == currentGeneration,
                          !Task.isCancelled else { break }
                    let msg = ProxyLogRedactor.redact(error.localizedDescription)
                    NSLog("[ProxyVPN] ⚠️ 首次启动 VPN 会话失败，准备刷新配置后重试一次：%@", msg)
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    await waitForTunnelToSettle(timeout: 1.5)
                }
            }

            if let lastAttemptError {
                let redacted = ProxyLogRedactor.redact("开启 VPN 失败：\(lastAttemptError.localizedDescription)")
                lastError = redacted
                applyStatus(manager?.connection.status ?? .disconnected)
            }
        } catch {
            lastError = ProxyLogRedactor.redact("开启 VPN 失败：\(error.localizedDescription)")
            applyStatus(manager?.connection.status ?? .disconnected)
        }
    }

    public func stop() async {
        await acquireLifecycleBusy()
        defer { isBusy = false }

        lifecycleGeneration &+= 1
        suppressDisconnectError = true

        do {
            var target = manager
            if target == nil {
                let managers = try await Self.loadAllManagers()
                target = matchManager(in: managers)
            }
            guard let target else {
                applyStatus(.disconnected)
                clearActiveConfigFromAppGroupIfNeeded()
                stopPolling()
                return
            }
            if target.connection.status != .disconnecting && target.connection.status != .disconnected && target.connection.status != .invalid {
                target.connection.stopVPNTunnel()
            }
            // 不关闭 target.isEnabled，避免下次开启重新触发系统配置激活竞态；仅关闭按需连接
            if target.isOnDemandEnabled {
                target.isOnDemandEnabled = false
                try? await Self.savePreferences(target)
            }
            self.manager = target
            applyStatus(target.connection.status)
            // 等待旧会话真正断开，避免后续立即重新连接时系统报内部错误
            await waitForTunnelToSettle(timeout: 3.0)
            applyStatus(manager?.connection.status ?? .disconnected)
            if connectionStatus == .disconnected || connectionStatus == .invalid {
                clearPendingRuntimeReload()
            }
            clearActiveConfigFromAppGroupIfNeeded()
            stopPolling()
            LoopbackVPNManager.shared.refreshStatus()
        } catch {
            lastError = ProxyLogRedactor.redact("断开代理失败：\(error.localizedDescription)")
        }
    }

    /// 在开启内置回环或 OTA 覆盖安装宿主前自动断开代理 VPN 并等待扩展进程退出。
    @discardableResult
    public func stopAndWaitUntilDisconnected(timeout: TimeInterval = 3.0) async -> Bool {
        var busyWait = 0
        while isBusy && busyWait < 60 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            busyWait += 1
        }

        if manager == nil, let managers = try? await Self.loadAllManagers() {
            let matched = matchManager(in: managers)
            self.manager = matched
            if let status = matched?.connection.status {
                applyStatus(status)
            }
        }

        let currentStatus = manager?.connection.status ?? .disconnected
        let shouldStop = isEnabled
            || currentStatus == .connected
            || currentStatus == .connecting
            || currentStatus == .reasserting
            || currentStatus == .disconnecting
        guard shouldStop else { return false }

        if currentStatus != .disconnecting {
            await stop()
        } else {
            await waitForTunnelToSettle(timeout: timeout)
        }

        let maxIterations = max(1, Int((timeout * 10).rounded(.up)))
        for _ in 0..<maxIterations {
            let status = manager?.connection.status ?? .disconnected
            if status == .disconnected || status == .invalid {
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        let settledStatus = manager?.connection.status ?? .disconnected
        if settledStatus != .disconnected && settledStatus != .invalid {
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        applyStatus(manager?.connection.status ?? .disconnected)
        clearActiveConfigFromAppGroupIfNeeded()
        LoopbackVPNManager.shared.refreshStatus()
        return true
    }

    public func refreshVPNStatus() {
        guard !isRefreshingVPNStatus, !isBusy else { return }
        isRefreshingVPNStatus = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isRefreshingVPNStatus = false }
            do {
                let managers = try await Self.loadAllManagers()
                // 若刷新期间已开始启动/停止流程，丢弃本次过期的状态快照，避免覆盖正在切换的 manager
                guard !self.isBusy else { return }
                let matched = self.matchManager(in: managers)
                self.manager = matched
                let status = matched?.connection.status ?? .disconnected
                self.applyStatus(status)
                LoopbackVPNManager.shared.refreshStatus()
                if status == .connected && self.telemetryObserverCount > 0 {
                    await self.refreshLiveTelemetry()
                }
            } catch {
                guard !self.isBusy else { return }
                self.applyStatus(.disconnected)
            }
        }
    }

    // MARK: - 运行期热切换（节点 / 模式 / 规则）

    public func selectNode(_ node: ProxyNode) {
        settings.selectedNodeID = node.id
        saveSettings()
        // 直连模式下无需重载运行中的隧道；代理模式直接热切换节点，连接/收尾中则记待重载
        guard settings.mode != .direct else { return }
        scheduleRuntimeReloadIfNeeded(fullReload: false)
    }

    public func setMode(_ mode: ProxyMode) {
        guard settings.mode != mode else { return }
        let previousMode = settings.mode
        settings.mode = mode
        saveSettings()
        if isEnabled || isBusy {
            if previousMode == .loopback || mode == .loopback {
                clearPendingRuntimeReload()
                Task { await restartTunnelForEngineSwitch() }
            } else {
                scheduleRuntimeReloadIfNeeded(fullReload: true)
            }
        }
    }

    public func updateSettings(_ block: (inout ProxySettings) -> Void) {
        block(&settings)
        saveSettings()
        scheduleRuntimeReloadIfNeeded(fullReload: true)
    }

    private func clearPendingRuntimeReload() {
        pendingRuntimeReload = false
        runtimeReloadRequestedAgain = false
        pendingFullReloadRequest = false
    }

    private func scheduleRuntimeReloadIfNeeded(fullReload: Bool) {
        guard settings.mode != .loopback, isEnabled || isBusy else { return }
        if fullReload {
            pendingFullReloadRequest = true
        }
        if connectionStatus == .connected, !isBusy, manager != nil {
            if isRuntimeReloadRunning {
                runtimeReloadRequestedAgain = true
                return
            }
            isRuntimeReloadRunning = true
            Task { await runRuntimeReloadWorker() }
        } else {
            pendingRuntimeReload = true
        }
    }

    private func flushPendingRuntimeReloadIfNeeded() {
        guard pendingRuntimeReload,
              !isBusy,
              connectionStatus == .connected,
              manager != nil else { return }
        scheduleRuntimeReloadIfNeeded(fullReload: pendingFullReloadRequest)
    }

    private func runRuntimeReloadWorker() async {
        defer { isRuntimeReloadRunning = false }
        repeat {
            runtimeReloadRequestedAgain = false
            let forceFullReload = pendingFullReloadRequest
            pendingFullReloadRequest = false
            await pushUpdatedConfigToRunningTunnel(allowSelectorFastPath: !forceFullReload)
        } while runtimeReloadRequestedAgain
            && settings.mode != .loopback
            && isEnabled
            && !isBusy
            && connectionStatus == .connected
            && manager != nil
        if runtimeReloadRequestedAgain || pendingFullReloadRequest {
            pendingRuntimeReload = true
        }
    }

    private func restartTunnelForEngineSwitch() async {
        clearPendingRuntimeReload()
        _ = await stopAndWaitUntilDisconnected()
        await start()
    }

    private func pushUpdatedConfigToRunningTunnel(allowSelectorFastPath: Bool) async {
        guard isEnabled, settings.mode != .loopback else { return }
        guard connectionStatus == .connected, let target = manager else {
            // VPN 尚在 connecting/reasserting 时避免 sendIPC 失败丢配置，连上后统一补发
            pendingRuntimeReload = true
            return
        }
        pendingRuntimeReload = false
        do {
            let configJSON = try SingBoxConfigGenerator.generateConfigJSON(
                node: selectedNode,
                settings: settings,
                rules: rules,
                allNodes: nodes,
                clashAPISecret: clashAPISecret
            )
            if let groupID = ProxyVPNEligibility.shared.resolvedAppGroupID {
                writeActiveConfigToAppGroup(configJSON, groupID: groupID)
            }
            if let proto = target.protocolConfiguration as? NETunnelProviderProtocol {
                var pc = proto.providerConfiguration ?? [:]
                pc[ProxySharedConstants.providerConfigJSONKey] = configJSON
                pc[ProxySharedConstants.providerConfigModeKey] = settings.mode.rawValue
                pc[ProxySharedConstants.providerConfigNodeNameKey] = selectedNode?.name ?? "直连模式"
                proto.providerConfiguration = pc
                target.protocolConfiguration = proto
            }

            // 节点切换优先走原子 selector 切换：运行中的 sing-box 已载入全部节点 outbound，
            // 只需通过 clash_api 修改 selector 默认成员，无需重建内核/TUN（避免十余秒重启与超时）。
            if allowSelectorFastPath, settings.mode != .direct, let node = selectedNode {
                let selectReq = ProxyIPCRequest(
                    action: .selectNode,
                    nodeName: node.name,
                    selectNodeID: node.id,
                    clashSecret: clashAPISecret
                )
                let selectResp = await sendIPC(selectReq, timeout: 5.0)
                if let selectResp, selectResp.ok {
                    lastError = nil
                    if let snap = selectResp.snapshot {
                        liveSnapshot = snap
                    }
                    try? await Self.savePreferences(target)
                    return
                }
                // 原子切换不可用（例如扩展尚未就绪/不支持 selector），回退完整热载
            }

            let req = ProxyIPCRequest(
                action: .reload,
                configJSON: configJSON,
                nodeName: selectedNode?.name ?? (settings.mode == .direct ? "直连模式" : ""),
                modeRaw: settings.mode.rawValue
            )
            // 先发送 IPC 让扩展立即热载入新配置；偏好保存放到响应之后，避免 savePreferences 系统往返
            // 串在热切换关键路径前面造成可感知延迟。
            let resp = await sendIPC(req, timeout: reloadIPCTimeout)
            guard let resp else {
                // 扩展热载无响应或被系统回收时，自动平滑重启隧道使新节点/配置立即生效，不再弹窗报错
                try? await Self.savePreferences(target)
                await restartTunnelForEngineSwitch()
                return
            }
            if !resp.ok, let msg = resp.message, msg == "NEED_RESTART" {
                try? await Self.savePreferences(target)
                await restartTunnelForEngineSwitch()
                return
            }
            try? await Self.savePreferences(target)
            if !resp.ok, let msg = resp.message {
                lastError = ProxyLogRedactor.redact(msg)
            } else {
                lastError = nil
                await refreshLiveTelemetry()
            }
        } catch {
            lastError = ProxyLogRedactor.redact(error.localizedDescription)
        }
    }

    // MARK: - 节点与订阅管理

    /// 节点/订阅变更后热重载运行中的配置，保证 selector 默认节点与可测速 outbounds 同步。
    private func reloadRunningTunnelAfterNodeMutation() {
        scheduleRuntimeReloadIfNeeded(fullReload: true)
    }

    @discardableResult
    public func importNodesFromText(_ rawText: String, sourceName: String = "手动导入") -> (added: Int, skipped: Int, message: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return (0, 0, "粘贴内容为空")
        }

        // 若粘贴的是单个 http/https 订阅链接，提醒或走订阅逻辑交由调用方识别
        do {
            let result = try SubscriptionParser.parsePayload(data: data, subscriptionID: nil)
            var updated = nodes
            for newNode in result.nodes {
                if let idx = updated.firstIndex(where: { $0.server == newNode.server && $0.port == newNode.port && $0.name == newNode.name && $0.subscriptionID == nil }) {
                    var replacement = newNode
                    replacement.id = updated[idx].id
                    updated[idx] = replacement
                } else {
                    updated.append(newNode)
                }
            }
            nodes = updated
            if settings.selectedNodeID == nil, let first = nodes.first {
                settings.selectedNodeID = first.id
                saveSettings()
            }
            ProxyStorage.shared.saveNodes(nodes)
            reloadRunningTunnelAfterNodeMutation()
            let msg = result.skippedCount > 0
                ? "成功导入 \(result.nodes.count) 个节点（\(result.formatDescription)），跳过 \(result.skippedCount) 条不支持或无效条目"
                : "成功导入 \(result.nodes.count) 个节点（\(result.formatDescription)）"
            importBannerMessage = msg
            return (result.nodes.count, result.skippedCount, msg)
        } catch {
            return (0, 0, ProxyLogRedactor.redact(error.localizedDescription))
        }
    }

    public func addAndFetchSubscription(name: String, urlString: String) async -> (success: Bool, message: String) {
        let cleanURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: cleanURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return (false, "请输入有效的 http:// 或 https:// 订阅链接")
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let subName = trimmedName.isEmpty ? (url.host ?? "我的订阅") : trimmedName
        let sub = ProxySubscription(name: subName, urlString: cleanURL)
        subscriptions.append(sub)
        ProxyStorage.shared.saveSubscriptions(subscriptions)
        return await refreshSubscription(sub)
    }

    public func refreshSubscription(_ sub: ProxySubscription) async -> (success: Bool, message: String) {
        isUpdatingSubscription = true
        defer { isUpdatingSubscription = false }

        do {
            let res = try await SubscriptionParser.fetchAndParse(subscription: sub)
            // 保留旧选中节点尽量通过 name+server+port 延续
            let prevSelected = selectedNode

            // 替换该订阅下所有节点
            var remaining = nodes.filter { $0.subscriptionID != sub.id }
            remaining.append(contentsOf: res.nodes)
            nodes = remaining
            ProxyStorage.shared.saveNodes(nodes)

            if let prev = prevSelected, prev.subscriptionID == sub.id,
               let rematch = res.nodes.first(where: { $0.name == prev.name && $0.server == prev.server && $0.port == prev.port }) {
                settings.selectedNodeID = rematch.id
                saveSettings()
            } else if settings.selectedNodeID == nil || !nodes.contains(where: { $0.id == settings.selectedNodeID }),
                      let first = nodes.first {
                settings.selectedNodeID = first.id
                saveSettings()
            }
            reloadRunningTunnelAfterNodeMutation()

            if let idx = subscriptions.firstIndex(where: { $0.id == sub.id }) {
                subscriptions[idx].lastUpdatedAt = Date()
                subscriptions[idx].nodeCount = res.nodes.count
                subscriptions[idx].usedBytes = res.usedBytes ?? subscriptions[idx].usedBytes
                subscriptions[idx].totalBytes = res.totalBytes ?? subscriptions[idx].totalBytes
                subscriptions[idx].expireTimestamp = res.expireTimestamp ?? subscriptions[idx].expireTimestamp
                subscriptions[idx].lastError = nil
                ProxyStorage.shared.saveSubscriptions(subscriptions)
            }

            let msg = res.skippedCount > 0
                ? "更新《\(sub.name)》成功：\(res.nodes.count) 个节点（\(res.formatDescription)），跳过 \(res.skippedCount) 条"
                : "更新《\(sub.name)》成功：\(res.nodes.count) 个节点（\(res.formatDescription)）"
            importBannerMessage = msg
            return (true, msg)
        } catch {
            let redactedErr = ProxyLogRedactor.redact(error.localizedDescription)
            if let idx = subscriptions.firstIndex(where: { $0.id == sub.id }) {
                subscriptions[idx].lastError = redactedErr
                ProxyStorage.shared.saveSubscriptions(subscriptions)
            }
            return (false, "更新失败：\(redactedErr)")
        }
    }

    public func refreshAllSubscriptions() async -> String {
        guard !subscriptions.isEmpty else { return "暂无可更新的订阅" }
        var okCount = 0
        var failCount = 0
        for sub in subscriptions {
            let res = await refreshSubscription(sub)
            if res.success { okCount += 1 } else { failCount += 1 }
        }
        return failCount == 0 ? "已更新全部 \(okCount) 个订阅" : "完成更新：\(okCount) 成功，\(failCount) 失败"
    }

    public func deleteSubscription(_ sub: ProxySubscription) {
        subscriptions.removeAll { $0.id == sub.id }
        nodes.removeAll { $0.subscriptionID == sub.id }
        if let sel = settings.selectedNodeID, !nodes.contains(where: { $0.id == sel }) {
            settings.selectedNodeID = nodes.first?.id
            saveSettings()
        }
        ProxyStorage.shared.saveSubscriptions(subscriptions)
        ProxyStorage.shared.saveNodes(nodes)
        reloadRunningTunnelAfterNodeMutation()
    }

    /// 手动添加节点（节点编辑页 / 快捷添加）；若当前尚未选中节点则自动选为新节点。
    @discardableResult
    public func addNode(_ node: ProxyNode) -> Bool {
        var newNode = node
        if newNode.id.isEmpty || nodes.contains(where: { $0.id == newNode.id }) {
            newNode.id = UUID().uuidString
        }
        nodes.append(newNode)
        if settings.selectedNodeID == nil || !nodes.contains(where: { $0.id == settings.selectedNodeID }) {
            settings.selectedNodeID = newNode.id
            saveSettings()
        }
        ProxyStorage.shared.saveNodes(nodes)
        reloadRunningTunnelAfterNodeMutation()
        return true
    }

    /// 编辑保存节点；若正在使用且该节点处于选中状态则热重载运行中的配置。
    public func updateNode(_ node: ProxyNode) {
        guard let idx = nodes.firstIndex(where: { $0.id == node.id }) else {
            _ = addNode(node)
            return
        }
        nodes[idx] = node
        ProxyStorage.shared.saveNodes(nodes)
        reloadRunningTunnelAfterNodeMutation()
    }

    /// 复制节点（参考小火箭的“复制节点”快捷操作）。
    public func duplicateNode(_ node: ProxyNode) {
        var copy = node
        copy.id = UUID().uuidString
        copy.name = node.name + " 副本"
        copy.lastLatencyMs = nil
        copy.lastTestedAt = nil
        if let idx = nodes.firstIndex(where: { $0.id == node.id }) {
            nodes.insert(copy, at: idx + 1)
        } else {
            nodes.append(copy)
        }
        ProxyStorage.shared.saveNodes(nodes)
        reloadRunningTunnelAfterNodeMutation()
    }

    public func deleteNode(_ node: ProxyNode) {
        nodes.removeAll { $0.id == node.id }
        if settings.selectedNodeID == node.id {
            settings.selectedNodeID = nodes.first?.id
            saveSettings()
        }
        ProxyStorage.shared.saveNodes(nodes)
        reloadRunningTunnelAfterNodeMutation()
    }

    /// 关闭顶部导入结果提示条（下一次导入同文案时仍会正常弹出）。
    public func dismissImportBanner() {
        if importBannerMessage != nil {
            importBannerMessage = nil
        }
    }

    /// 关闭顶部错误提示条，避免陈旧错误常驻页面。
    public func dismissLastError() {
        if lastError != nil {
            lastError = nil
        }
    }

    // MARK: - 自动测速

    /// 取消正在进行的全部测速（第一延迟逐节点循环在完成当前节点后停止）。
    public func cancelLatencyTest() {
        guard isTestingLatency else { return }
        latencyTestCancelRequested = true
    }

    /// 双延迟测速：
    /// - 左：物理网卡直连 TCP 握手延迟（UDP 协议显示 UDP，开 VPN 时强制绑定物理接口绕开 TUN）
    /// - 右：VPN 已连接时经扩展进程内 clash_api 对每个节点 outbound 发测试请求，返回经节点总耗时
    public func testAllNodesLatency(autoSelectFastest: Bool = false) async {
        guard !isTestingLatency, !nodes.isEmpty else { return }
        isTestingLatency = true
        latencyTestCancelRequested = false

        let currentNodes = nodes
        testingNodeIDs = Set(currentNodes.map(\.id))
        defer {
            isTestingLatency = false
            latencyTestCancelRequested = false
            testingNodeIDs.removeAll()
        }

        let bypassTunnel = isEnabled
        let canURLTest = isEnabled
            && connectionStatus == .connected
            && settings.mode != .loopback
        let now = Date()

        // 完整清空上一轮测速结果，避免测速中/失败时残留过期延迟
        for idx in nodes.indices {
            nodes[idx].lastLatencyMs = nil
            nodes[idx].lastLatencyFailed = nil
            nodes[idx].lastURLTestLatencyMs = nil
            nodes[idx].lastURLTestFailed = nil
        }

        // 第一延迟：受控并发 TCP 握手（并发上限 6），每测完一个立即增量更新 UI
        var tcpIterator = currentNodes.makeIterator()
        await withTaskGroup(of: (String, ProxyLatencyResult).self) { group in
            for _ in 0..<6 {
                guard let node = tcpIterator.next() else { break }
                group.addTask {
                    let res = await ProxyLatencyTester.probeNode(node, bypassTunnel: bypassTunnel)
                    return (node.id, res)
                }
            }
            while let (nodeID, result) = await group.next() {
                if let idx = nodes.firstIndex(where: { $0.id == nodeID }) {
                    switch result {
                    case .success(let ms):
                        nodes[idx].lastLatencyMs = ms
                        nodes[idx].lastLatencyFailed = false
                    case .timeout:
                        nodes[idx].lastLatencyMs = nil
                        nodes[idx].lastLatencyFailed = true
                    case .unsupportedUDP:
                        nodes[idx].lastLatencyMs = nil
                        nodes[idx].lastLatencyFailed = false
                    }
                    nodes[idx].lastTestedAt = now
                }
                if !canURLTest {
                    testingNodeIDs.remove(nodeID)
                }
                if latencyTestCancelRequested || Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let nextNode = tcpIterator.next() {
                    group.addTask {
                        let res = await ProxyLatencyTester.probeNode(nextNode, bypassTunnel: bypassTunnel)
                        return (nextNode.id, res)
                    }
                }
            }
        }
        ProxyStorage.shared.saveNodes(nodes)

        // 第二延迟：经节点请求测试地址（需要 VPN 正在运行且非仅回环模式；受控并发上限 3 控制扩展内存）
        if canURLTest && !latencyTestCancelRequested && !Task.isCancelled {
            let secret = clashAPISecret
            var urlIterator = currentNodes.makeIterator()
            await withTaskGroup(of: (String, ProxyIPCResponse?).self) { group in
                for _ in 0..<3 {
                    guard let node = urlIterator.next() else { break }
                    let req = ProxyIPCRequest(
                        action: .urlTest,
                        urlTestNodeID: node.id,
                        clashSecret: secret
                    )
                    group.addTask { [weak self] in
                        let resp = await self?.sendIPC(req, timeout: 8.0)
                        return (node.id, resp)
                    }
                }
                while let (nodeID, resp) = await group.next() {
                    testingNodeIDs.remove(nodeID)
                    if let idx = nodes.firstIndex(where: { $0.id == nodeID }) {
                        if let resp, resp.urlTestOutcome == "success", let ms = resp.urlTestDelayMs {
                            nodes[idx].lastURLTestLatencyMs = ms
                            nodes[idx].lastURLTestFailed = false
                        } else if let resp, resp.urlTestOutcome == "timeout" {
                            nodes[idx].lastURLTestLatencyMs = nil
                            nodes[idx].lastURLTestFailed = true
                        } else {
                            nodes[idx].lastURLTestLatencyMs = nil
                            nodes[idx].lastURLTestFailed = nil
                        }
                        nodes[idx].lastTestedAt = now
                    }
                    if latencyTestCancelRequested || Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    if let nextNode = urlIterator.next() {
                        let req = ProxyIPCRequest(
                            action: .urlTest,
                            urlTestNodeID: nextNode.id,
                            clashSecret: secret
                        )
                        group.addTask { [weak self] in
                            let resp = await self?.sendIPC(req, timeout: 8.0)
                            return (nextNode.id, resp)
                        }
                    }
                }
            }
            ProxyStorage.shared.saveNodes(nodes)
        }

        if autoSelectFastest, !latencyTestCancelRequested {
            let rightCandidates = nodes.compactMap { node -> (ProxyNode, Int)? in
                guard let ms = node.lastURLTestLatencyMs else { return nil }
                return (node, ms)
            }
            let leftCandidates = nodes.compactMap { node -> (ProxyNode, Int)? in
                guard node.lastLatencyFailed != true, let ms = node.lastLatencyMs else { return nil }
                return (node, ms)
            }
            let pool = !rightCandidates.isEmpty ? rightCandidates : leftCandidates
            if let fastest = pool.min(by: { $0.1 < $1.1 })?.0 {
                selectNode(fastest)
            }
        }
    }

    /// 单节点即时测速（节点菜单触发）。
    public func testSingleNodeLatency(_ node: ProxyNode) async {
        guard !testingNodeIDs.contains(node.id) else { return }
        testingNodeIDs.insert(node.id)
        defer { testingNodeIDs.remove(node.id) }

        if let idx = nodes.firstIndex(where: { $0.id == node.id }) {
            nodes[idx].lastLatencyMs = nil
            nodes[idx].lastLatencyFailed = nil
            nodes[idx].lastURLTestLatencyMs = nil
            nodes[idx].lastURLTestFailed = nil
        }

        let bypassTunnel = isEnabled
        let canURLTest = isEnabled
            && connectionStatus == .connected
            && settings.mode != .loopback
        let now = Date()

        let tcpResult = await ProxyLatencyTester.probeNode(node, bypassTunnel: bypassTunnel)
        if let idx = nodes.firstIndex(where: { $0.id == node.id }) {
            switch tcpResult {
            case .success(let ms):
                nodes[idx].lastLatencyMs = ms
                nodes[idx].lastLatencyFailed = false
            case .timeout:
                nodes[idx].lastLatencyMs = nil
                nodes[idx].lastLatencyFailed = true
            case .unsupportedUDP:
                nodes[idx].lastLatencyMs = nil
                nodes[idx].lastLatencyFailed = false
            }
            nodes[idx].lastTestedAt = now
        }

        if canURLTest {
            let req = ProxyIPCRequest(
                action: .urlTest,
                urlTestNodeID: node.id,
                clashSecret: clashAPISecret
            )
            let resp = await sendIPC(req, timeout: 8.0)
            if let idx = nodes.firstIndex(where: { $0.id == node.id }) {
                if let resp, resp.urlTestOutcome == "success", let ms = resp.urlTestDelayMs {
                    nodes[idx].lastURLTestLatencyMs = ms
                    nodes[idx].lastURLTestFailed = false
                } else if let resp, resp.urlTestOutcome == "timeout" {
                    nodes[idx].lastURLTestLatencyMs = nil
                    nodes[idx].lastURLTestFailed = true
                } else {
                    nodes[idx].lastURLTestLatencyMs = nil
                    nodes[idx].lastURLTestFailed = nil
                }
                nodes[idx].lastTestedAt = now
            }
        }
        ProxyStorage.shared.saveNodes(nodes)
    }

    // MARK: - 自定义规则管理

    public func addRule(matchType: ProxyRuleMatchType, value: String, action: ProxyRuleAction) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let rule = ProxyRule(matchType: matchType, value: trimmed, action: action, isEnabled: true)
        rules.insert(rule, at: 0)
        ProxyStorage.shared.saveRules(rules)
        scheduleRuntimeReloadIfNeeded(fullReload: true)
    }

    public func toggleRule(_ rule: ProxyRule) {
        guard let idx = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[idx].isEnabled.toggle()
        ProxyStorage.shared.saveRules(rules)
        scheduleRuntimeReloadIfNeeded(fullReload: true)
    }

    public func deleteRule(_ rule: ProxyRule) {
        rules.removeAll { $0.id == rule.id }
        ProxyStorage.shared.saveRules(rules)
        scheduleRuntimeReloadIfNeeded(fullReload: true)
    }

    // MARK: - 遥测状态与脱敏日志 IPC（仅在代理详情页可见时按需轮询，杜绝全局主线程重绘）

    public func beginLiveTelemetryMonitoring() {
        telemetryObserverCount += 1
        updatePollingState()
        if connectionStatus == .connected {
            Task { await refreshLiveTelemetry() }
        }
    }

    public func endLiveTelemetryMonitoring() {
        telemetryObserverCount = max(0, telemetryObserverCount - 1)
        updatePollingState()
    }

    public func refreshLiveTelemetry() async {
        guard connectionStatus == .connected else {
            if liveSnapshot != nil {
                liveSnapshot = nil
            }
            return
        }
        guard !isRefreshingTelemetry else { return }
        isRefreshingTelemetry = true
        defer { isRefreshingTelemetry = false }

        if let statusResp = await sendIPC(ProxyIPCRequest(action: .status)),
           let snap = statusResp.snapshot {
            if self.liveSnapshot != snap {
                self.liveSnapshot = snap
            }
            if let err = snap.lastError, !err.isEmpty {
                let redacted = ProxyLogRedactor.redact(err)
                if self.lastError != redacted {
                    self.lastError = redacted
                }
            }
        }
    }

    public func refreshLogs() async {
        if connectionStatus == .connected,
           let resp = await sendIPC(ProxyIPCRequest(action: .logs)),
           let remoteLogs = resp.logs {
            let nextLogs = remoteLogs.map { ProxyLogRedactor.redact($0) }
            if self.logs != nextLogs {
                self.logs = nextLogs
            }
            return
        }
        if let groupID = ProxyVPNEligibility.shared.resolvedAppGroupID {
            let logURL = ProxySharedConstants.localPrivateWorkingDirectory(appGroupID: groupID)
                .appendingPathComponent(ProxySharedConstants.logFileName)
            let nextLogs = await Task.detached(priority: .utility) { () -> [String]? in
                guard let raw = try? String(contentsOf: logURL, encoding: .utf8) else { return nil }
                return raw.components(separatedBy: "\n").filter { !$0.isEmpty }.map { ProxyLogRedactor.redact($0) }
            }.value
            if let nextLogs, self.logs != nextLogs {
                self.logs = nextLogs
            }
        }
    }

    public func clearLogs() async {
        _ = await sendIPC(ProxyIPCRequest(action: .clearLogs))
        if let groupID = ProxyVPNEligibility.shared.resolvedAppGroupID {
            let logURL = ProxySharedConstants.localPrivateWorkingDirectory(appGroupID: groupID)
                .appendingPathComponent(ProxySharedConstants.logFileName)
            try? FileManager.default.removeItem(at: logURL)
        }
        self.logs = []
    }

    // MARK: - 内部私有辅助

    private func saveSettings() {
        ProxyStorage.shared.saveSettings(settings)
    }

    @discardableResult
    private func writeActiveConfigToAppGroup(_ configJSON: String, groupID: String) -> Bool {
        let dir = ProxySharedConstants.localPrivateWorkingDirectory(appGroupID: groupID)
        let url = dir.appendingPathComponent(ProxySharedConstants.activeConfigFileName)
        guard let data = configJSON.data(using: .utf8) else { return false }
        do {
            try data.write(to: url, options: [.atomic])
            ProxySharedConstants.applySensitiveFileProtection(at: url)
            return true
        } catch {
            return false
        }
    }

    private func clearActiveConfigFromAppGroupIfNeeded() {
        guard settings.clearConfigOnDisconnect,
              let groupID = ProxyVPNEligibility.shared.resolvedAppGroupID else { return }
        let dir = ProxySharedConstants.localPrivateWorkingDirectory(appGroupID: groupID)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(ProxySharedConstants.activeConfigFileName))
    }

    private func handleStatusChange() {
        guard let manager else {
            refreshVPNStatus()
            return
        }
        let status = manager.connection.status
        applyStatus(status)
        LoopbackVPNManager.shared.refreshStatus()
        if status == .connected {
            flushPendingRuntimeReloadIfNeeded()
            if telemetryObserverCount > 0 {
                Task { await refreshLiveTelemetry() }
            }
        } else if status == .disconnected || status == .invalid {
            clearPendingRuntimeReload()
            if liveSnapshot != nil {
                liveSnapshot = nil
            }
            clearActiveConfigFromAppGroupIfNeeded()
            // 主动断开 / 引擎切换 / 正在重新连接期间，不读取旧会话遗留的断开错误，
            // 也避免异步回调在稍后成功连接后又把“VPN 会话失败（内部错误）”写回界面
            guard !suppressDisconnectError, !isBusy else { return }
            let generationAtDisconnect = lifecycleGeneration
            manager.connection.fetchLastDisconnectError { [weak self] err in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.lifecycleGeneration == generationAtDisconnect,
                          !self.isBusy,
                          self.connectionStatus == .disconnected || self.connectionStatus == .invalid,
                          let err else { return }
                    let msg = ProxyLogRedactor.redact(err.localizedDescription)
                    if !msg.isEmpty && self.lastError != msg {
                        self.lastError = msg
                    }
                }
            }
        }
    }

    /// 等待正在进行的启动/停止流程结束，并将 isBusy 占位（@MainActor 原子获取）
    private func acquireLifecycleBusy() async {
        while isBusy {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        isBusy = true
    }

    private enum StartupOutcome {
        case connected
        case stillConnecting
        case failed(Error?)
    }

    /// 监控异步启动状态：捕获 startVPNTunnel 返回成功但随后数百毫秒内崩溃断开的错误。
    /// startVPNTunnel 刚返回时系统状态可能仍短暂停留在 disconnected，先给 450ms 过渡宽限，
    /// 避免把正常的异步 connecting 误判为失败后触发整套重试（会额外增加数秒延迟）。
    private func waitForStartupOutcome(manager: NETunnelProviderManager, timeout: TimeInterval) async -> StartupOutcome {
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        let graceDeadline = start.addingTimeInterval(0.45)
        var sawTransition = false
        while Date() < deadline {
            if Task.isCancelled { return .stillConnecting }
            let status = manager.connection.status
            applyStatus(status)
            switch status {
            case .connected:
                return .connected
            case .connecting, .reasserting:
                sawTransition = true
            case .disconnecting:
                sawTransition = true
            case .disconnected, .invalid:
                if sawTransition || Date() >= graceDeadline {
                    let err = await fetchDisconnectError(from: manager)
                    return .failed(err)
                }
            @unknown default:
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return .stillConnecting
    }

    private func fetchDisconnectError(from manager: NETunnelProviderManager) async -> Error? {
        final class ErrorBox: @unchecked Sendable {
            private let lock = NSLock()
            private var cont: CheckedContinuation<Error?, Never>?
            private var done = false

            init(_ cont: CheckedContinuation<Error?, Never>) {
                self.cont = cont
            }

            func finish(_ err: Error?) {
                lock.lock()
                guard !done else {
                    lock.unlock()
                    return
                }
                done = true
                let c = cont
                cont = nil
                lock.unlock()
                c?.resume(returning: err)
            }
        }

        return await withCheckedContinuation { continuation in
            let box = ErrorBox(continuation)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                box.finish(nil)
            }
            manager.connection.fetchLastDisconnectError { err in
                box.finish(err)
            }
        }
    }

    /// 等待 Packet Tunnel 会话离开 connecting/disconnecting/reasserting 等过渡状态
    private func waitForTunnelToSettle(timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let status = manager?.connection.status ?? .disconnected
            if status == .disconnected || status == .invalid {
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func applyStatus(_ status: NEVPNStatus) {
        if connectionStatus != status {
            connectionStatus = status
        }
        let nextEnabled: Bool
        switch status {
        case .connected, .connecting, .reasserting:
            nextEnabled = true
        default:
            nextEnabled = false
        }
        if isEnabled != nextEnabled {
            isEnabled = nextEnabled
        }
        updatePollingState()
    }

    private func updatePollingState() {
        if telemetryObserverCount > 0 && connectionStatus == .connected {
            startPollingIfNeeded()
        } else {
            stopPolling()
        }
    }

    private func startPollingIfNeeded() {
        guard pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.telemetryObserverCount > 0, self.connectionStatus == .connected else { return }
                await self.refreshLiveTelemetry()
            }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func sendIPC(_ request: ProxyIPCRequest, timeout: TimeInterval = 8.0) async -> ProxyIPCResponse? {
        guard let session = manager?.connection as? NETunnelProviderSession,
              let payload = try? JSONEncoder().encode(request) else {
            return nil
        }

        final class IPCBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<ProxyIPCResponse?, Never>?
            private var finished = false

            init(_ continuation: CheckedContinuation<ProxyIPCResponse?, Never>) {
                self.continuation = continuation
            }

            func complete(_ response: ProxyIPCResponse?) {
                lock.lock()
                guard !finished else {
                    lock.unlock()
                    return
                }
                finished = true
                let cont = continuation
                continuation = nil
                lock.unlock()
                cont?.resume(returning: response)
            }
        }

        return await withCheckedContinuation { continuation in
            let box = IPCBox(continuation)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                box.complete(nil)
            }
            do {
                try session.sendProviderMessage(payload) { data in
                    guard let data,
                          let resp = try? JSONDecoder().decode(ProxyIPCResponse.self, from: data) else {
                        box.complete(nil)
                        return
                    }
                    box.complete(resp)
                }
            } catch {
                box.complete(nil)
            }
        }
    }

    private func matchManager(in managers: [NETunnelProviderManager]) -> NETunnelProviderManager? {
        let extID = ProxyVPNEligibility.shared.extensionBundleIdentifier
        return managers.first { mgr in
            if let proto = mgr.protocolConfiguration as? NETunnelProviderProtocol {
                if proto.providerBundleIdentifier == extID {
                    return true
                }
                if (proto.providerConfiguration?["role"] as? String) == ProxySharedConstants.providerRole {
                    return true
                }
            }
            return mgr.localizedDescription == ProxySharedConstants.vpnDisplayName
                || mgr.localizedDescription == "Gnoix 网络代理"
        }
    }

    private func removeLegacyLoopbackManagersIfPresent(in managers: [NETunnelProviderManager]) async {
        let extID = ProxyVPNEligibility.shared.extensionBundleIdentifier
        for legacy in managers {
            let proto = legacy.protocolConfiguration as? NETunnelProviderProtocol
            let bundleID = proto?.providerBundleIdentifier ?? ""
            let isLegacyLoopback = (bundleID != extID && bundleID.hasSuffix(".loopback"))
                || legacy.localizedDescription == "Gnoix 内置回环 VPN"
            if isLegacyLoopback {
                if legacy.connection.status == .connected || legacy.connection.status == .connecting {
                    legacy.connection.stopVPNTunnel()
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    legacy.removeFromPreferences { _ in
                        continuation.resume()
                    }
                }
            }
        }
    }

    private static func loadAllManagers() async throws -> [NETunnelProviderManager] {
        try await withCheckedThrowingContinuation { continuation in
            NETunnelProviderManager.loadAllFromPreferences { managers, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: managers ?? [])
                }
            }
        }
    }

    private static func savePreferences(_ manager: NETunnelProviderManager) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.saveToPreferences { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private static func loadPreferences(_ manager: NETunnelProviderManager) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.loadFromPreferences { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}
