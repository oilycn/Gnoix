import Darwin
import Foundation
import Libbox
import NetworkExtension

/// Gnoix 内置网络代理 Packet Tunnel Provider（基于 libbox 低内存运行）。
///
/// 同时兼容两种沙盒模式：
/// - 共享模式：存在共同 App Group 时从共享容器读写运行配置与日志；
/// - 单描述文件模式：无 App Group 时自动使用扩展私有目录 + `providerConfiguration` / `options` + IPC 通信。
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let stateLock = NSLock()
    private var _commandServer: LibboxCommandServer?
    private var _platformInterface: ExtensionPlatformInterface?
    private var _isServiceRunning: Bool = false
    private var _isLoopbackOnlyRunning: Bool = false
    private var _startedAt: Date?
    private var _activeNodeName: String = "未选择节点"
    private var _activeModeRaw: String = "rule"
    private var _activeClashAPISecret: String?
    private var _lastErrorMessage: String?

    private var commandServer: LibboxCommandServer? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _commandServer }
        set { stateLock.lock(); _commandServer = newValue; stateLock.unlock() }
    }
    private var platformInterface: ExtensionPlatformInterface? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _platformInterface }
        set { stateLock.lock(); _platformInterface = newValue; stateLock.unlock() }
    }
    private var isServiceRunning: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isServiceRunning }
        set { stateLock.lock(); _isServiceRunning = newValue; stateLock.unlock() }
    }
    private var isLoopbackOnlyRunning: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isLoopbackOnlyRunning }
        set { stateLock.lock(); _isLoopbackOnlyRunning = newValue; stateLock.unlock() }
    }
    private var startedAt: Date? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _startedAt }
        set { stateLock.lock(); _startedAt = newValue; stateLock.unlock() }
    }
    private var activeNodeName: String {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _activeNodeName }
        set { stateLock.lock(); _activeNodeName = newValue; stateLock.unlock() }
    }
    private var activeModeRaw: String {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _activeModeRaw }
        set { stateLock.lock(); _activeModeRaw = newValue; stateLock.unlock() }
    }
    private var activeClashAPISecret: String? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _activeClashAPISecret }
        set { stateLock.lock(); _activeClashAPISecret = newValue; stateLock.unlock() }
    }
    private var lastErrorMessage: String? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _lastErrorMessage }
        set { stateLock.lock(); _lastErrorMessage = newValue; stateLock.unlock() }
    }

    private let coreQueue = DispatchQueue(label: "cn.oily.gnoix.proxy.core", qos: .userInitiated)
    private var ringLogger: ExtensionRingLogger?
    private var workingDir: URL?
    private var usingAppGroup: Bool = false
    private let localLoopbackIPBytes: [UInt8] = [10, 7, 0, 2]
    private let peerLoopbackIPBytes: [UInt8] = [10, 7, 0, 1]

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let protoConfig = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        let groupCandidate = (protoConfig?[ProxySharedConstants.providerConfigAppGroupKey] as? String)
            ?? discoverSelfAppGroupID()

        let resolvedGroup = groupCandidate.flatMap { gid in
            ProxySharedConstants.resolveAccessibleAppGroup(candidates: [gid])
        }
        self.usingAppGroup = (resolvedGroup != nil)
        if let groupURL = resolvedGroup?.containerURL {
            DispatchQueue.global(qos: .background).async {
                Self.reportOwnContainerStorage(toGroupURL: groupURL)
            }
        }

        let workDir = ProxySharedConstants.localPrivateWorkingDirectory(appGroupID: resolvedGroup?.groupID)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("GnoixProxyTmp", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        self.workingDir = workDir

        let logger = ExtensionRingLogger(workingDirectory: workDir)
        self.ringLogger = logger
        logger.append("[Tunnel] 准备启动统一 VPN（存储模式：\(self.usingAppGroup ? "AppGroup" : "扩展独立沙盒")）")

        self.activeModeRaw = (options?[ProxySharedConstants.providerConfigModeKey] as? String)
            ?? (protoConfig?[ProxySharedConstants.providerConfigModeKey] as? String)
            ?? "rule"

        // 纯回环模式：不启动 Go/libbox，零内存开销完成 10.7.0.2 <-> 10.7.0.1 三层反射
        if activeModeRaw == "loopback" {
            self.activeNodeName = "仅本地回环 (10.7.0.1)"
            // 使用与反射目标 10.7.0.1 不同的保留地址，避免内核将 10.7.0.1 排除出隧道
            let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
            let ipv4 = NEIPv4Settings(addresses: ["10.7.0.2"], subnetMasks: ["255.255.255.0"])
            ipv4.includedRoutes = [NEIPv4Route(destinationAddress: "10.7.0.1", subnetMask: "255.255.255.255")]
            settings.ipv4Settings = ipv4
            settings.mtu = 1500

            setTunnelNetworkSettings(settings) { [weak self] err in
                guard let self else {
                    completionHandler(err)
                    return
                }
                if let err {
                    let msg = ProxyLogRedactor.redact(err.localizedDescription)
                    self.lastErrorMessage = msg
                    logger.append("[Loopback] ❌ 启动失败：\(msg)")
                    completionHandler(err)
                    return
                }
                self.isLoopbackOnlyRunning = true
                self.startedAt = Date()
                self.lastErrorMessage = nil
                self.reflectLoopbackPackets()
                logger.append("[Loopback] ✅ 仅本地回环隧道已启动 (10.7.0.2 ⇄ 10.7.0.1)")
                completionHandler(nil)
            }
            return
        }

        syncBundledRuleSets(to: workDir, logger: logger)

        self.activeNodeName = (options?[ProxySharedConstants.providerConfigNodeNameKey] as? String)
            ?? (protoConfig?[ProxySharedConstants.providerConfigNodeNameKey] as? String)
            ?? "未命名节点"

        guard let rawConfig = loadConfigJSON(options: options, protoConfig: protoConfig, workingDir: workDir) else {
            let err = NSError(domain: "GnoixProxyTunnel", code: 10, userInfo: [NSLocalizedDescriptionKey: "未找到代理运行时配置，请返回 Gnoix 重新连接"])
            lastErrorMessage = err.localizedDescription
            logger.append("[Tunnel] ❌ \(err.localizedDescription)")
            completionHandler(err)
            return
        }

        let resolvedConfig = resolveRuntimePlaceholders(in: rawConfig, workingDir: workDir)
        let configSecret = Self.extractClashAPISecret(from: resolvedConfig)

        // 必须切到独立后台队列执行 libbox 启动：NEPacketTunnelProvider 的回调与 setTunnelNetworkSettings completion
        // 同在系统串行队列触发，若在 startTunnel 内同步阻塞等待 openTun(semaphore.wait) 会直接死锁卡在「连接中」。
        coreQueue.async { [weak self] in
            guard let self else {
                completionHandler(nil)
                return
            }
            do {
                // 1. 激活 Go 运行时低内存上限与积极 GC（防止超出 iOS 50MB Extension 限制）
                LibboxSetMemoryLimit(true)

                let setupOpts = LibboxSetupOptions()
                // basePath 使用临时短目录（避免 iOS App Group 路径过长），且本扩展通过 NE handleAppMessage IPC 通信，无需监听 command.sock
                setupOpts.basePath = tempDir.path
                setupOpts.workingPath = workDir.path
                setupOpts.tempPath = tempDir.path
                setupOpts.commandServerListenPort = 0
                setupOpts.commandServerSecret = ""
                setupOpts.logMaxLines = 300
                setupOpts.debug = false

                var setupErr: NSError?
                if !LibboxSetup(setupOpts, &setupErr), let setupErr {
                    throw setupErr
                }

                let platform = ExtensionPlatformInterface(provider: self, logger: logger)
                self.platformInterface = platform

                var serverErr: NSError?
                guard let server = LibboxNewCommandServer(platform, platform, &serverErr) else {
                    throw serverErr ?? NSError(domain: "GnoixProxyTunnel", code: 11, userInfo: [NSLocalizedDescriptionKey: "创建 libbox 服务失败"])
                }
                self.commandServer = server
                logger.append("[Tunnel] Libbox 初始化完成，开始加载内核与创建 TUN...")

                // 注：LibboxNewCommandServer 已完成 StartedService 创建；iOS 沙盒 App Group 路径会超过 Darwin 104B unix socket 限制，
                // 因此不调用 server.start()（不创建 command.sock），直接通过 startOrReloadService 启动内核并使用 NE IPC 控制。
                try server.startOrReloadService(resolvedConfig, options: LibboxOverrideOptions())

                self.isServiceRunning = true
                self.activeClashAPISecret = configSecret
                self.startedAt = Date()
                self.lastErrorMessage = nil
                logger.append("[Tunnel] ✅ 代理 + 本地回环隧道已启动（节点：\(self.activeNodeName)，模式：\(self.activeModeRaw)）")
                completionHandler(nil)
            } catch {
                let msg = ProxyLogRedactor.redact(error.localizedDescription)
                self.lastErrorMessage = msg
                logger.append("[Tunnel] ❌ 启动失败：\(msg)")
                self.stopCore()
                completionHandler(NSError(domain: "GnoixProxyTunnel", code: 12, userInfo: [NSLocalizedDescriptionKey: msg]))
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        ringLogger?.append("[Tunnel] 正在断开 VPN（reason=\(reason.rawValue)）")
        isLoopbackOnlyRunning = false
        coreQueue.async { [weak self] in
            self?.stopCore()
            completionHandler()
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        coreQueue.async { [weak self] in
            self?.commandServer?.pause()
            completionHandler()
        }
    }

    override func wake() {
        coreQueue.async { [weak self] in
            self?.commandServer?.wake()
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let req = try? JSONDecoder().decode(ProxyIPCRequest.self, from: messageData) else {
            reply(ProxyIPCResponse(ok: false, message: "无效 IPC 请求"), to: completionHandler)
            return
        }

        switch req.action {
        case .status:
            let snap = ProxyIPCStatusSnapshot(
                isRunning: isServiceRunning || isLoopbackOnlyRunning,
                startedAt: startedAt,
                activeNodeName: activeNodeName,
                modeRaw: activeModeRaw,
                memoryMB: currentMemoryMB(),
                lastError: lastErrorMessage,
                usingAppGroup: usingAppGroup
            )
            reply(ProxyIPCResponse(ok: true, snapshot: snap), to: completionHandler)

        case .logs:
            let lines = ringLogger?.readRecentLines(limit: 250) ?? []
            reply(ProxyIPCResponse(ok: true, logs: lines), to: completionHandler)

        case .clearLogs:
            ringLogger?.clear()
            reply(ProxyIPCResponse(ok: true), to: completionHandler)

        case .selectNode:
            // 节点原子切换：所有节点已作为独立 outbound 载入运行中的 sing-box，
            // 只需通过扩展进程内 clash_api 修改 selector 默认成员，无需重启内核/TUN。
            guard let nodeID = req.selectNodeID, !nodeID.isEmpty else {
                reply(ProxyIPCResponse(ok: false, message: "缺少目标节点 ID"), to: completionHandler)
                return
            }
            if isLoopbackOnlyRunning || activeModeRaw == "loopback" {
                reply(ProxyIPCResponse(ok: false, message: "NEED_RESTART"), to: completionHandler)
                return
            }
            guard isServiceRunning, commandServer != nil,
                  let secret = activeClashAPISecret ?? req.clashSecret,
                  !secret.isEmpty else {
                reply(ProxyIPCResponse(ok: false, message: "SELECTOR_UNAVAILABLE"), to: completionHandler)
                return
            }
            let selectorLogger = self.ringLogger
            Task { [weak self] in
                let result = await Self.clashSelect(nodeID: nodeID, secret: secret, logger: selectorLogger)
                guard let self else {
                    completionHandler?(nil)
                    return
                }
                guard result.ok else {
                    self.reply(ProxyIPCResponse(ok: false, message: result.message ?? "SELECTOR_UNAVAILABLE"), to: completionHandler)
                    return
                }
                if let name = req.nodeName, !name.isEmpty {
                    self.activeNodeName = name
                }
                self.lastErrorMessage = nil
                self.ringLogger?.append("[Tunnel] ⚡ 已热切换节点（\(self.activeNodeName)，无需重启内核）")
                let snap = ProxyIPCStatusSnapshot(
                    isRunning: true,
                    startedAt: self.startedAt,
                    activeNodeName: self.activeNodeName,
                    modeRaw: self.activeModeRaw,
                    memoryMB: self.currentMemoryMB(),
                    lastError: nil,
                    usingAppGroup: self.usingAppGroup
                )
                self.reply(ProxyIPCResponse(ok: true, snapshot: snap), to: completionHandler)
            }

        case .urlTest:
            // 第二延迟代测：主 App 重启后内存中的 clashAPISecret 可能与运行中隧道不一致，
            // 优先使用扩展自身在加载配置时解析到的 activeClashAPISecret
            guard isServiceRunning, commandServer != nil, !isLoopbackOnlyRunning,
                  let nodeID = req.urlTestNodeID,
                  let secret = self.activeClashAPISecret ?? req.clashSecret,
                  !secret.isEmpty else {
                reply(ProxyIPCResponse(ok: false, urlTestOutcome: "unavailable"), to: completionHandler)
                return
            }
            let logger = self.ringLogger
            Task { [weak self] in
                let (delayMs, outcome) = await Self.clashDelay(nodeID: nodeID, secret: secret, logger: logger)
                self?.reply(
                    ProxyIPCResponse(ok: outcome == "success", urlTestDelayMs: delayMs, urlTestOutcome: outcome),
                    to: completionHandler
                )
            }

        case .reload:
            if isLoopbackOnlyRunning || req.modeRaw == "loopback" {
                reply(ProxyIPCResponse(ok: false, message: "NEED_RESTART"), to: completionHandler)
                return
            }
            guard let workDir = workingDir, let rawConfig = req.configJSON else {
                reply(ProxyIPCResponse(ok: false, message: "服务未运行或配置缺失"), to: completionHandler)
                return
            }
            let resolvedConfig = resolveRuntimePlaceholders(in: rawConfig, workingDir: workDir)
            let reloadSecret = Self.extractClashAPISecret(from: resolvedConfig)
            let reloadStartedAt = Date()
            coreQueue.async { [weak self] in
                guard let self, let server = self.commandServer else {
                    self?.reply(ProxyIPCResponse(ok: false, message: "服务未运行"), to: completionHandler)
                    return
                }
                do {
                    // 先标记未运行并关闭旧服务释放内存，避免 50MB iOS Extension 限制下新旧叠加；
                    // 只有新配置启动成功后才恢复 isServiceRunning，防止热载失败时 status 误报“已连接”。
                    self.isServiceRunning = false
                    try? server.closeService()
                    try server.startOrReloadService(resolvedConfig, options: LibboxOverrideOptions())
                    self.isServiceRunning = true
                    if let reloadSecret, !reloadSecret.isEmpty {
                        self.activeClashAPISecret = reloadSecret
                    }
                    if let name = req.nodeName, !name.isEmpty { self.activeNodeName = name }
                    if let mode = req.modeRaw, !mode.isEmpty { self.activeModeRaw = mode }
                    self.lastErrorMessage = nil
                    let elapsedMs = Int(Date().timeIntervalSince(reloadStartedAt) * 1000)
                    self.ringLogger?.append("[Tunnel] 🔄 已热切换（节点：\(self.activeNodeName)，模式：\(self.activeModeRaw)，耗时 \(elapsedMs)ms）")
                    let snap = ProxyIPCStatusSnapshot(
                        isRunning: true,
                        startedAt: self.startedAt,
                        activeNodeName: self.activeNodeName,
                        modeRaw: self.activeModeRaw,
                        memoryMB: self.currentMemoryMB(),
                        lastError: nil,
                        usingAppGroup: self.usingAppGroup
                    )
                    self.reply(ProxyIPCResponse(ok: true, snapshot: snap), to: completionHandler)
                } catch {
                    self.isServiceRunning = false
                    let msg = ProxyLogRedactor.redact(error.localizedDescription)
                    let elapsedMs = Int(Date().timeIntervalSince(reloadStartedAt) * 1000)
                    self.lastErrorMessage = msg
                    self.ringLogger?.append("[Tunnel] ❌ 热切换失败（耗时 \(elapsedMs)ms）：\(msg)")
                    self.reply(ProxyIPCResponse(ok: false, message: msg), to: completionHandler)
                }
            }
        }
    }

    // MARK: - 内部辅助

    private func stopCore() {
        isServiceRunning = false
        isLoopbackOnlyRunning = false
        activeClashAPISecret = nil
        try? commandServer?.closeService()
        commandServer?.close()
        commandServer = nil
        platformInterface = nil
        startedAt = nil
    }

    /// 纯回环模式下的 10.7.0.2 ⇄ 10.7.0.1 三层数据包反射循环（兼容自签/多开/JIT）。
    private func reflectLoopbackPackets() {
        guard isLoopbackOnlyRunning else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self, self.isLoopbackOnlyRunning else { return }
            if packets.isEmpty {
                // 系统挂起恢复或网络切换时偶发空回调，不能中止递归读包，否则 10.7.0.1 反射会永久失联。
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.reflectLoopbackPackets()
                }
                return
            }

            var outPackets: [Data] = []
            var outProtocols: [NSNumber] = []

            autoreleasepool {
                outPackets.reserveCapacity(packets.count)
                outProtocols.reserveCapacity(packets.count)

                for (index, packet) in packets.enumerated() where index < protocols.count {
                    let proto = protocols[index]
                    guard proto.int32Value == AF_INET, packet.count >= 20 else { continue }

                    let version = packet[0] >> 4
                    let headerLength = Int(packet[0] & 0x0F) * 4
                    guard version == 4, headerLength >= 20, headerLength <= packet.count else { continue }

                    guard packet[12] == self.localLoopbackIPBytes[0],
                          packet[13] == self.localLoopbackIPBytes[1],
                          packet[14] == self.localLoopbackIPBytes[2],
                          packet[15] == self.localLoopbackIPBytes[3],
                          packet[16] == self.peerLoopbackIPBytes[0],
                          packet[17] == self.peerLoopbackIPBytes[1],
                          packet[18] == self.peerLoopbackIPBytes[2],
                          packet[19] == self.peerLoopbackIPBytes[3] else {
                        continue
                    }

                    var reflected = packet
                    for offset in 0..<4 {
                        let tmp = reflected[12 + offset]
                        reflected[12 + offset] = reflected[16 + offset]
                        reflected[16 + offset] = tmp
                    }

                    outPackets.append(reflected)
                    outProtocols.append(proto)
                }
            }

            if !outPackets.isEmpty {
                self.packetFlow.writePackets(outPackets, withProtocols: outProtocols)
            }
            self.reflectLoopbackPackets()
        }
    }

    private func discoverSelfAppGroupID() -> String? {
        let extProv = Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        let entitlements = ProxySharedConstants.readProvisionEntitlements(at: extProv)
        let groups = ProxySharedConstants.extractAppGroups(from: entitlements)
        return ProxySharedConstants.resolveAccessibleAppGroup(candidates: groups)?.groupID
    }

    private func loadConfigJSON(
        options: [String: NSObject]?,
        protoConfig: [String: Any]?,
        workingDir: URL
    ) -> String? {
        if let optJSON = options?[ProxySharedConstants.providerConfigJSONKey] as? String, !optJSON.isEmpty {
            return optJSON
        }
        let appGroupFile = workingDir.appendingPathComponent(ProxySharedConstants.activeConfigFileName)
        if usingAppGroup, let diskJSON = try? String(contentsOf: appGroupFile, encoding: .utf8), !diskJSON.isEmpty {
            return diskJSON
        }
        if let protoJSON = protoConfig?[ProxySharedConstants.providerConfigJSONKey] as? String, !protoJSON.isEmpty {
            return protoJSON
        }
        return nil
    }

    private func syncBundledRuleSets(to workingDir: URL, logger: ExtensionRingLogger) {
        let fm = FileManager.default
        for name in ["geosite-cn", "geoip-cn"] {
            let dst = workingDir.appendingPathComponent("\(name).srs")
            guard let bundled = Bundle.main.url(forResource: name, withExtension: "srs") else {
                logger.append("[RuleSet] ⚠️ 扩展包内缺少 \(name).srs")
                continue
            }
            if !fm.fileExists(atPath: dst.path) {
                try? fm.copyItem(at: bundled, to: dst)
            }
        }
    }

    private func resolveRuntimePlaceholders(in json: String, workingDir: URL) -> String {
        let geositeURL = workingDir.appendingPathComponent("geosite-cn.srs")
        let geoipURL = workingDir.appendingPathComponent("geoip-cn.srs")
        let cacheURL = workingDir.appendingPathComponent("cache.db")
        return json
            .replacingOccurrences(of: "__GNOIX_GEOSITE_CN_PATH__", with: geositeURL.path)
            .replacingOccurrences(of: "__GNOIX_GEOIP_CN_PATH__", with: geoipURL.path)
            .replacingOccurrences(of: "__GNOIX_CACHE_DB_PATH__", with: cacheURL.path)
    }

    private func currentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }

    private static func extractClashAPISecret(from configJSON: String) -> String? {
        guard let data = configJSON.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let experimental = root["experimental"] as? [String: Any],
              let clashAPI = experimental["clash_api"] as? [String: Any],
              let secret = clashAPI["secret"] as? String,
              !secret.isEmpty else {
            return nil
        }
        return secret
    }

    /// 进程内调 sing-box clash_api：PUT /proxies/proxy 修改 selector 当前节点（无需重启内核/TUN）。
    private static func clashSelect(nodeID: String, secret: String, logger: ExtensionRingLogger?) async -> (ok: Bool, message: String?) {
        let tag = ProxySharedConstants.nodeOutboundTag(nodeID: nodeID)
        guard let body = try? JSONSerialization.data(withJSONObject: ["name": tag]) else {
            return (false, "SELECTOR_UNAVAILABLE")
        }
        let resp = await loopbackClashRequest(
            method: "PUT",
            pathAndQuery: "/proxies/proxy",
            secret: secret,
            body: body,
            timeoutSeconds: 4.0
        )
        if let errMsg = resp.errorMessage {
            logger?.append("[Selector] 切换 \(tag) 异常：\(errMsg)")
            return (false, "SELECTOR_UNAVAILABLE")
        }
        if (200...299).contains(resp.statusCode) {
            return (true, nil)
        }
        logger?.append("[Selector] 切换 \(tag) 失败 (HTTP \(resp.statusCode))")
        return (false, "SELECTOR_UNAVAILABLE")
    }

    /// 进程内调 sing-box clash_api：GET /proxies/{tag}/delay?url=generate_204，
    /// 返回 (毫秒, 类别)。401/404 判 unavailable，其余失败/503/504 判 timeout。
    private static func clashDelay(nodeID: String, secret: String, logger: ExtensionRingLogger?) async -> (Int?, String) {
        let tag = ProxySharedConstants.nodeOutboundTag(nodeID: nodeID)
        var components = URLComponents()
        components.path = "/proxies/\(tag)/delay"
        components.queryItems = [
            URLQueryItem(name: "url", value: "https://cp.cloudflare.com/generate_204"),
            URLQueryItem(name: "timeout", value: "5000")
        ]
        guard let pathAndQuery = components.string else { return (nil, "unavailable") }
        let resp = await loopbackClashRequest(
            method: "GET",
            pathAndQuery: pathAndQuery,
            secret: secret,
            body: nil,
            timeoutSeconds: 7.0
        )
        if let errMsg = resp.errorMessage {
            logger?.append("[URLTest] 节点 \(tag) 测速异常：\(errMsg)")
            return (nil, "unavailable")
        }
        if resp.statusCode == 200,
           let data = resp.body,
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let delay = (object["delay"] as? NSNumber)?.intValue ?? (object["delay"] as? Int) {
            return (max(1, delay), "success")
        }
        if resp.statusCode == 401 || resp.statusCode == 404 {
            logger?.append("[URLTest] 节点 \(tag) 测速不可用 (HTTP \(resp.statusCode))")
            return (nil, "unavailable")
        }
        logger?.append("[URLTest] 节点 \(tag) 测速失败 (HTTP \(resp.statusCode))")
        return (nil, "timeout")
    }

    /// 轻量 POSIX Loopback HTTP/1.1 请求（直连 127.0.0.1:clashAPIPort，绕开扩展内 URLSession/CFNetwork 开销与挂起问题）。
    private static func loopbackClashRequest(
        method: String,
        pathAndQuery: String,
        secret: String,
        body: Data?,
        timeoutSeconds: TimeInterval
    ) async -> (statusCode: Int, body: Data?, errorMessage: String?) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
                guard sock >= 0 else {
                    continuation.resume(returning: (0, nil, "socket failed: errno=\(errno)"))
                    return
                }
                defer { Darwin.close(sock) }

                var noSigPipe: Int32 = 1
                _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

                let flags = fcntl(sock, F_GETFL, 0)
                if flags >= 0 {
                    _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
                }

                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = UInt16(ProxySharedConstants.clashAPIPort).bigEndian
                _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

                let connRes = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        Darwin.connect(sock, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                if connRes != 0 {
                    let err = errno
                    guard err == EINPROGRESS else {
                        continuation.resume(returning: (0, nil, "connect failed: errno=\(err)"))
                        return
                    }
                    var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                    let pollConn = poll(&pfd, 1, 1500)
                    var soErr: Int32 = 0
                    var soLen = socklen_t(MemoryLayout<Int32>.size)
                    guard pollConn > 0,
                          getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0,
                          soErr == 0 else {
                        continuation.resume(returning: (0, nil, "connect timeout/error: errno=\(soErr)"))
                        return
                    }
                }

                var headerText = "\(method) \(pathAndQuery) HTTP/1.1\r\n"
                    + "Host: 127.0.0.1:\(ProxySharedConstants.clashAPIPort)\r\n"
                    + "Authorization: Bearer \(secret)\r\n"
                    + "Connection: close\r\n"
                if let body, !body.isEmpty {
                    headerText += "Content-Type: application/json\r\n"
                    headerText += "Content-Length: \(body.count)\r\n"
                }
                headerText += "\r\n"

                var reqData = Data(headerText.utf8)
                if let body, !body.isEmpty {
                    reqData.append(body)
                }

                let deadline = Date().addingTimeInterval(timeoutSeconds)
                var sentOffset = 0
                let totalSend = reqData.count
                while sentOffset < totalSend {
                    let remainMs = Int32(max(100, deadline.timeIntervalSinceNow * 1000))
                    if deadline.timeIntervalSinceNow <= 0 {
                        continuation.resume(returning: (0, nil, "write timeout"))
                        return
                    }
                    var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                    let p = poll(&pfd, 1, remainMs)
                    if p <= 0 {
                        continuation.resume(returning: (0, nil, "write poll failed"))
                        return
                    }
                    let written: Int = reqData.withUnsafeBytes { rawBuf in
                        guard let base = rawBuf.baseAddress else { return -1 }
                        return Darwin.send(sock, base.advanced(by: sentOffset), totalSend - sentOffset, 0)
                    }
                    if written > 0 {
                        sentOffset += written
                    } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                        continue
                    } else {
                        continuation.resume(returning: (0, nil, "send failed: errno=\(errno)"))
                        return
                    }
                }

                var rawResp = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                let separator = Data("\r\n\r\n".utf8)
                var parsedStatus: Int?
                var contentLength: Int?
                var isChunked = false
                var headerEndIndex: Int?

                while deadline.timeIntervalSinceNow > 0 {
                    let remainMs = Int32(max(50, min(500, deadline.timeIntervalSinceNow * 1000)))
                    var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
                    let p = poll(&pfd, 1, remainMs)
                    if p == 0 {
                        continue
                    }
                    if p < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    let n = Darwin.recv(sock, &buffer, buffer.count, 0)
                    if n > 0 {
                        rawResp.append(buffer, count: n)
                        if headerEndIndex == nil, let range = rawResp.range(of: separator) {
                            headerEndIndex = range.upperBound
                            let headerStr = String(data: rawResp[..<range.lowerBound], encoding: .utf8) ?? ""
                            let lines = headerStr.components(separatedBy: "\r\n")
                            if let statusLine = lines.first {
                                let parts = statusLine.split(separator: " ")
                                if parts.count >= 2, let code = Int(parts[1]) {
                                    parsedStatus = code
                                }
                            }
                            for line in lines.dropFirst() {
                                let lower = line.lowercased()
                                if lower.hasPrefix("content-length:") {
                                    let val = lower.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                                    contentLength = Int(val)
                                } else if lower.hasPrefix("transfer-encoding:") && lower.contains("chunked") {
                                    isChunked = true
                                }
                            }
                        }

                        if let hEnd = headerEndIndex {
                            let bodySlice = rawResp[hEnd...]
                            if parsedStatus == 204 || parsedStatus == 304 {
                                break
                            }
                            if let expectedLen = contentLength, bodySlice.count >= expectedLen {
                                break
                            }
                            if isChunked, let endMarker = "0\r\n\r\n".data(using: .utf8),
                               rawResp.range(of: endMarker, in: hEnd..<rawResp.count) != nil {
                                break
                            }
                        }
                    } else if n == 0 {
                        break
                    } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }

                guard let statusCode = parsedStatus, let hEnd = headerEndIndex else {
                    continuation.resume(returning: (0, nil, "empty or timeout response"))
                    return
                }
                var bodyOut = Data(rawResp[hEnd...])
                if let expectedLen = contentLength, bodyOut.count > expectedLen {
                    bodyOut = bodyOut.prefix(expectedLen)
                } else if isChunked {
                    bodyOut = decodeChunkedHTTPBody(bodyOut)
                }
                continuation.resume(returning: (statusCode, bodyOut, nil))
            }
        }
    }

    private static func decodeChunkedHTTPBody(_ data: Data) -> Data {
        var out = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while index < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex) else { break }
            let sizeStr = (String(data: data[index..<lineEnd.lowerBound], encoding: .utf8) ?? "")
                .split(separator: ";").first.map(String.init) ?? ""
            guard let chunkSize = Int(sizeStr.trimmingCharacters(in: .whitespacesAndNewlines), radix: 16),
                  chunkSize > 0 else {
                break
            }
            let chunkStart = lineEnd.upperBound
            let chunkEnd = min(data.endIndex, chunkStart + chunkSize)
            out.append(data[chunkStart..<chunkEnd])
            let afterChunk = chunkEnd + 2
            guard afterChunk <= data.endIndex else { break }
            index = afterChunk
        }
        return out
    }

    private static func reportOwnContainerStorage(toGroupURL groupURL: URL) {
        let fm = FileManager.default
        let homeURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey]

        func dirBytes(_ dir: URL) -> Int64 {
            guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: keys, options: []) else { return 0 }
            var total: Int64 = 0
            var seen = Set<String>()
            for case let fileURL as URL in enumerator {
                autoreleasepool {
                    guard let vals = try? fileURL.resourceValues(forKeys: Set(keys)),
                          vals.isSymbolicLink != true,
                          vals.isRegularFile == true else { return }
                    var st = stat()
                    guard lstat(fileURL.path, &st) == 0 else { return }
                    let key = "\(st.st_dev):\(st.st_ino)"
                    guard seen.insert(key).inserted else { return }
                    if let alloc = vals.totalFileAllocatedSize {
                        total += Int64(alloc)
                    } else if st.st_blocks > 0 {
                        total += Int64(st.st_blocks) * 512
                    } else {
                        total += Int64(vals.fileSize ?? 0)
                    }
                }
            }
            return total
        }

        let totalBytes = dirBytes(homeURL)
        let cacheBytes = dirBytes(homeURL.appendingPathComponent("Library/Caches", isDirectory: true))
            + dirBytes(fm.temporaryDirectory)
        let payload: [String: Any] = [
            "id": "proxytunnel",
            "name": "Gnoix VPN 扩展",
            "bytes": totalBytes,
            "cacheBytes": cacheBytes,
            "updatedAt": Int64(Date().timeIntervalSince1970)
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }
        let reportDir = groupURL.appendingPathComponent(".gnoix_ext_storage", isDirectory: true)
        try? fm.createDirectory(at: reportDir, withIntermediateDirectories: true)
        try? data.write(to: reportDir.appendingPathComponent("proxytunnel.json"), options: [.atomic])
    }

    private func reply(_ response: ProxyIPCResponse, to completionHandler: ((Data?) -> Void)?) {
        let data = try? JSONEncoder().encode(response)
        completionHandler?(data)
    }
}
