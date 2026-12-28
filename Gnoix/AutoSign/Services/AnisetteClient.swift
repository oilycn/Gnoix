import Foundation
import CommonCrypto

/// 自建與 SideStore 官方 Anisette 协议客户端 (完整支持 Anisette V3 无状态持久化协议 + V1 兼容回退)
/// 对齐 Dadoum/anisette-v3-server 与 SideStore/isideload 架构：
/// 首次通过 /v3/provisioning_session 激活生成本机专属 adi.pb，
/// 后续所有请求通过 POST /v3/get_headers 传入同一份 identifier + adi.pb，
/// 确保 MachineID (X-Apple-I-MD-M) 永久 100% 恒定不变，同时每次获取最新鲜的 60 秒动态 OTP (X-Apple-I-MD)，彻底根治 1100！
public final class AnisetteClient {
    public static let shared = AnisetteClient()
    
    private let session: URLSession
    private let cacheLock = NSLock()
    private var clientInfoCache: [String: (clientInfo: String, userAgent: String)] = [:]
    
    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15.0
        configuration.timeoutIntervalForResource = 30.0
        self.session = URLSession(configuration: configuration)
    }
    
    /// 标准 Anisette 请求头定义
    public struct Headers {
        public static let machineID = "X-Apple-I-MD-M"
        public static let oneTimePassword = "X-Apple-I-MD"
        public static let routingInfo = "X-Apple-I-MD-RINFO"
        public static let localUserID = "X-Apple-I-MD-LU"
        public static let serialNumber = "X-Apple-I-SRL-NO"
        public static let timeZone = "X-Apple-I-TimeZone"
        public static let locale = "X-Apple-Locale"
    }
    
    /// Anisette 凭证实际来源（用于日志展示与隔离远程节点健康度统计）
    public enum AnisetteSource: Sendable, Equatable {
        case onDevice
        case remote(serverURL: String)
    }

    /// 双轨获取 Anisette 凭证：
    /// - `.onDevice`：仅端内引擎；
    /// - `.smartHybrid`：端内优先，失败时自动回退已配置的远程 Anisette 节点；
    /// - `.remoteOnly`：仅远程服务器。
    public func resolveAnisetteHeaders(
        config: AutoSignConfig,
        accountScope: String? = nil
    ) async throws -> (headers: [String: String], engineName: String, source: AnisetteSource) {
        let trimmedRemote = config.anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)

        switch config.anisetteMode {
        case .onDevice:
            let localHeaders = try await OnDeviceAnisetteProvider.shared.fetchHeaders(accountScope: accountScope)
            return (localHeaders, "端内 Anisette 引擎", .onDevice)

        case .smartHybrid:
            do {
                let localHeaders = try await OnDeviceAnisetteProvider.shared.fetchHeaders(accountScope: accountScope)
                return (localHeaders, "端内 Anisette 引擎", .onDevice)
            } catch {
                NSLog("[Anisette] ⚠️ 端内引擎获取失败（%@），准备回退远程兜底节点...", error.localizedDescription)
                guard !trimmedRemote.isEmpty else {
                    throw error
                }
                let remoteHeaders = try await fetchAnisetteHeaders(serverURLString: trimmedRemote)
                return (remoteHeaders, "远程兜底 Anisette (\(trimmedRemote))", .remote(serverURL: trimmedRemote))
            }

        case .remoteOnly:
            guard !trimmedRemote.isEmpty else {
                throw NSError(domain: "AnisetteError", code: 400, userInfo: [NSLocalizedDescriptionKey: "请先配置 Anisette 服务器地址"])
            }
            let remoteHeaders = try await fetchAnisetteHeaders(serverURLString: trimmedRemote)
            return (remoteHeaders, "远程 Anisette 服务器 (\(trimmedRemote))", .remote(serverURL: trimmedRemote))
        }
    }

    /// 测试与自建 Anisette 服务器的连通性
    public func testConnection(serverURLString: String) async throws -> [String: String] {
        guard !serverURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(domain: "AnisetteError", code: 400, userInfo: [NSLocalizedDescriptionKey: "Anisette 服务器地址不能为空"])
        }
        return try await fetchAnisetteHeaders(serverURLString: serverURLString)
    }
    
    // MARK: - Anisette V3 原生协议实现 (对齐 SideStore / isideload remote_v3)
    
    private func normalizeBaseURL(_ raw: String) -> String {
        var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.lowercased().hasPrefix("http://") && !clean.lowercased().hasPrefix("https://") {
            clean = "https://" + clean
        }
        while clean.hasSuffix("/") {
            clean.removeLast()
        }
        return clean
    }
    
    /// 探测服务器的 /v3/client_info，若成功则表明该服务器支持标准 Anisette V3 协议
    private func fetchV3ClientInfo(baseURL: String) async -> (clientInfo: String, userAgent: String)? {
        if let cached = cacheLock.withLock({ clientInfoCache[baseURL] }) {
            return cached
        }
        
        guard let url = URL(string: "\(baseURL)/v3/client_info") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 6.0
        
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cInfo = (json["client_info"] as? String) ?? (json["X-MMe-Client-Info"] as? String),
              !cInfo.isEmpty else {
            return nil
        }
        let uAgent = (json["user_agent"] as? String) ?? (json["User-Agent"] as? String) ?? "akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0"
        // 苹果 GSA 对 `<macOS;...>` 形式的新版 client-info 会返回 503；
        // 统一成 AltStore / PR #21 使用的 `<Mac OS X;...>`，与非 V3 认证路径保持一致。
        let normalizedClientInfo = cInfo.replacingOccurrences(of: "<macOS;", with: "<Mac OS X;")
        let pair = (normalizedClientInfo, uAgent)
        
        cacheLock.withLock { clientInfoCache[baseURL] = pair }
        return pair
    }
    
    /// 执行标准 Anisette V3 WebSocket Provisioning 激活，生成与本机绑定的永久 adi.pb
    private func provisionV3(
        baseURL: String,
        identifier: UUID,
        clientInfo: String,
        userAgent: String
    ) async throws -> Data {
        NSLog("[Anisette V3] 🚀 正在向 %@ 发起首次 V3 硬件身份激活 (/v3/provisioning_session)...", baseURL)
        let deviceId = identifier.uuidString.uppercased()
        let idBytes = AnisetteCredentialStore.uuidToBytes(identifier)
        let idBase64 = Data(idBytes).base64EncodedString()
        
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime]
        // 与 AltStore / 服务端 V1 provisioning 对齐：Apple 的 lookup/start/finish 需要 X-Apple-I-MD-LU。
        let localUserID = AnisetteCredentialStore.computeLocalUserID(for: identifier)
        
        func makeAppleRequest(url: URL, method: String, body: Data? = nil) -> URLRequest {
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.httpBody = body
            req.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
            req.setValue("*/*", forHTTPHeaderField: "Accept")
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            req.setValue(clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
            req.setValue(deviceId, forHTTPHeaderField: "X-Mme-Device-Id")
            req.setValue(localUserID, forHTTPHeaderField: "X-Apple-I-MD-LU")
            req.setValue(dateFormatter.string(from: Date()), forHTTPHeaderField: "X-Apple-I-Client-Time")
            req.setValue("en_US", forHTTPHeaderField: "X-Apple-Locale")
            req.setValue("UTC", forHTTPHeaderField: "X-Apple-I-TimeZone")
            return req
        }
        
        // Apple 的 503/403 常带 HTML 正文，直接解析 plist 只会得到含糊的“未返回有效字段”，
        // 这里先按 HTTP 状态抛出，便于区分网络、风控和协议问题。
        func ensureAppleSuccess(_ response: URLResponse, stage: String) throws {
            guard let http = response as? HTTPURLResponse,
                  !(200...299).contains(http.statusCode) else { return }
            throw NSError(
                domain: "AnisetteV3",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Apple \(stage) 返回 HTTP \(http.statusCode)"]
            )
        }
        
        // 1. 向 Apple GrandSlam lookup 获取 midStartProvisioning 和 midFinishProvisioning 地址
        guard let lookupURL = URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup") else {
            throw NSError(domain: "AnisetteV3", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的 Apple lookup URL"])
        }
        let (lookupData, lookupResponse) = try await session.data(for: makeAppleRequest(url: lookupURL, method: "GET"))
        try ensureAppleSuccess(lookupResponse, stage: "lookup")
        guard let lookupPlist = try PropertyListSerialization.propertyList(from: lookupData, format: nil) as? [String: Any],
              let urls = lookupPlist["urls"] as? [String: String],
              let startStr = urls["midStartProvisioning"], let startURL = URL(string: startStr),
              let finishStr = urls["midFinishProvisioning"], let finishURL = URL(string: finishStr) else {
            throw NSError(domain: "AnisetteV3", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法从 Apple lookup 解析设备激活地址"])
        }
        
        // 2. 建立 WebSocket 连接至 wss://<host>/v3/provisioning_session
        let wsURLString = baseURL
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://") + "/v3/provisioning_session"
        guard let wsURL = URL(string: wsURLString) else {
            throw NSError(domain: "AnisetteV3", code: -3, userInfo: [NSLocalizedDescriptionKey: "无效的 V3 WebSocket URL: \(wsURLString)"])
        }
        
        let wsTask = session.webSocketTask(with: wsURL)
        wsTask.resume()
        defer { wsTask.cancel(with: .normalClosure, reason: nil) }
        
        while true {
            let message = try await wsTask.receive()
            let text: String
            switch message {
            case .string(let s):
                text = s
            case .data(let d):
                text = String(data: d, encoding: .utf8) ?? ""
            @unknown default:
                text = ""
            }
            
            guard let msgData = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: msgData) as? [String: Any],
                  let result = json["result"] as? String else {
                throw NSError(domain: "AnisetteV3", code: -4, userInfo: [NSLocalizedDescriptionKey: "V3 激活通道返回非法报文: \(text)"])
            }
            
            switch result {
            case "GiveIdentifier":
                let payload = try JSONSerialization.data(withJSONObject: ["identifier": idBase64])
                try await wsTask.send(.string(String(data: payload, encoding: .utf8)!))
                
            case "GiveStartProvisioningData":
                let body = try PropertyListSerialization.data(
                    fromPropertyList: ["Header": [String: Any](), "Request": [String: Any]()],
                    format: .xml,
                    options: 0
                )
                let (sData, sResponse) = try await session.data(for: makeAppleRequest(url: startURL, method: "POST", body: body))
                try ensureAppleSuccess(sResponse, stage: "midStartProvisioning")
                guard let sPlist = try PropertyListSerialization.propertyList(from: sData, format: nil) as? [String: Any],
                      let respDict = sPlist["Response"] as? [String: Any],
                      let spim = respDict["spim"] as? String else {
                    throw NSError(domain: "AnisetteV3", code: -5, userInfo: [NSLocalizedDescriptionKey: "Apple midStartProvisioning 未返回有效 spim"])
                }
                let payload = try JSONSerialization.data(withJSONObject: ["spim": spim])
                try await wsTask.send(.string(String(data: payload, encoding: .utf8)!))
                
            case "GiveEndProvisioningData":
                guard let cpim = json["cpim"] as? String else {
                    throw NSError(domain: "AnisetteV3", code: -6, userInfo: [NSLocalizedDescriptionKey: "V3 服务器未返回 cpim"])
                }
                let body = try PropertyListSerialization.data(
                    fromPropertyList: ["Header": [String: Any](), "Request": ["cpim": cpim]],
                    format: .xml,
                    options: 0
                )
                let (fData, fResponse) = try await session.data(for: makeAppleRequest(url: finishURL, method: "POST", body: body))
                try ensureAppleSuccess(fResponse, stage: "midFinishProvisioning")
                guard let fPlist = try PropertyListSerialization.propertyList(from: fData, format: nil) as? [String: Any],
                      let respDict = fPlist["Response"] as? [String: Any],
                      let ptm = respDict["ptm"] as? String,
                      let tk = respDict["tk"] as? String else {
                    throw NSError(domain: "AnisetteV3", code: -7, userInfo: [NSLocalizedDescriptionKey: "Apple midFinishProvisioning 未返回有效 ptm/tk"])
                }
                // Apple 在 finish 响应里同时返回了本次 provisioning 的 routing（X-Apple-I-MD-RINFO）。
                // 标准 V3 客户端通常只转发 ptm/tk，导致部分后端（如 macOS adid）拿不到 routing 而激活失败；
                // 这里一并转发：支持该扩展的服务端直接使用，不支持的服务端会忽略未知字段。
                var finishPayload: [String: Any] = ["ptm": ptm, "tk": tk]
                if let routingInfo = Self.routingInfo(from: respDict, response: fResponse) {
                    finishPayload["X-Apple-I-MD-RINFO"] = routingInfo
                }
                let payload = try JSONSerialization.data(withJSONObject: finishPayload)
                try await wsTask.send(.string(String(data: payload, encoding: .utf8)!))
                
            case "ProvisioningSuccess":
                guard let adiPbBase64 = json["adi_pb"] as? String,
                      let adiPbData = Data(base64Encoded: adiPbBase64),
                      !adiPbData.isEmpty else {
                    throw NSError(domain: "AnisetteV3", code: -8, userInfo: [NSLocalizedDescriptionKey: "V3 ProvisioningSuccess 缺少有效的 adi_pb"])
                }
                AnisetteCredentialStore.shared.saveAdiPb(identifier: identifier, adiPb: adiPbData, forServer: baseURL)
                NSLog("[Anisette V3] 🎉 远程 V3 硬件身份激活成功！已持久化保存共享 adi.pb (%ld 字节)", adiPbData.count)
                return adiPbData
                
            default:
                let errMsg = (json["message"] as? String) ?? result
                throw NSError(domain: "AnisetteV3", code: -9, userInfo: [NSLocalizedDescriptionKey: "V3 激活失败: \(errMsg)"])
            }
        }
    }
    
    /// 从 Apple midFinishProvisioning 响应中提取本次 provisioning 的 routing（X-Apple-I-MD-RINFO）。
    /// 苹果可能以 plist 整数或字符串返回；个别链路会把它放进 HTTP 响应头。
    private static func routingInfo(from responseDict: [String: Any], response: URLResponse) -> String? {
        if let value = responseDict["X-Apple-I-MD-RINFO"] as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed != "0" { return trimmed }
        }
        if let value = responseDict["X-Apple-I-MD-RINFO"] as? NSNumber {
            let trimmed = value.stringValue
            if !trimmed.isEmpty, trimmed != "0" { return trimmed }
        }
        if let http = response as? HTTPURLResponse,
           let value = http.value(forHTTPHeaderField: "X-Apple-I-MD-RINFO") {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed != "0" { return trimmed }
        }
        return nil
    }
    
    /// 调用 POST /v3/get_headers，使用本地持久化的同一份 adi.pb 换取最新鲜的 60s OTP 与固定不变的 MachineID
    private func requestV3GetHeaders(
        baseURL: String,
        identifier: UUID,
        adiPb: Data,
        clientInfo: String,
        userAgent: String
    ) async throws -> [String: String] {
        guard let url = URL(string: "\(baseURL)/v3/get_headers") else {
            throw NSError(domain: "AnisetteV3", code: 400, userInfo: [NSLocalizedDescriptionKey: "无效的 /v3/get_headers URL"])
        }
        
        let idBase64 = Data(AnisetteCredentialStore.uuidToBytes(identifier)).base64EncodedString()
        let adiBase64 = adiPb.base64EncodedString()
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "identifier": idBase64,
            "adi_pb": adiBase64
        ])
        
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "AnisetteV3", code: 500, userInfo: [NSLocalizedDescriptionKey: "/v3/get_headers 响应异常"])
        }
        
        let result = (json["result"] as? String) ?? ""
        guard result == "Headers",
              let otp = json["X-Apple-I-MD"] as? String, !otp.isEmpty,
              let machineID = json["X-Apple-I-MD-M"] as? String, !machineID.isEmpty else {
            let msg = (json["message"] as? String) ?? result
            throw NSError(domain: "AnisetteV3NeedsProvision", code: 412, userInfo: [NSLocalizedDescriptionKey: "V3 get_headers 需要重新激活: \(msg)"])
        }
        
        let rinfo: String
        if let value = json["X-Apple-I-MD-RINFO"] as? String {
            rinfo = value
        } else if let value = json["X-Apple-I-MD-RINFO"] as? NSNumber {
            // 部分 V3 服务端会把 routing 序列化成数字，不能静默回退到 Android 的 17106176。
            rinfo = value.stringValue
        } else {
            rinfo = "17106176"
        }
        let deviceID = identifier.uuidString.uppercased()
        let localUserID = AnisetteCredentialStore.computeLocalUserID(for: identifier)
        
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withInternetDateTime]
        let nowStr = df.string(from: Date())
        
        return [
            "X-Apple-I-MD": otp,
            "X-Apple-I-MD-M": machineID,
            "X-Apple-I-MD-RINFO": rinfo,
            "X-Apple-I-MD-LU": localUserID,
            "X-Mme-Device-Id": deviceID,
            "X-Apple-I-SRL-NO": "0",
            "X-MMe-Client-Info": clientInfo,
            "User-Agent": userAgent,
            "X-Apple-I-Client-Time": nowStr,
            "X-Apple-Locale": "en_US",
            "X-Apple-I-TimeZone": "UTC"
        ]
    }
    
    /// 从 Anisette 服务拉取认证头 (优先使用 SideStore V3 有状态固定 MachineID 协议，自动回退 V1)
    public func fetchAnisetteHeaders(serverURLString: String) async throws -> [String: String] {
        let baseURL = normalizeBaseURL(serverURLString)
        
        // 🌟 1. 优先检测并走标准 Anisette V3 协议 (如 new.ani.sidestore.io / ani.sidestore.io)
        if let v3Info = await fetchV3ClientInfo(baseURL: baseURL) {
            let identifier: UUID
            let adiPb: Data
            if let shared = AnisetteCredentialStore.shared.loadAdiPb(forServer: baseURL) {
                identifier = shared.identifier
                adiPb = shared.adiPb
            } else {
                identifier = AnisetteCredentialStore.shared.getOrGenerateDeviceUID()
                adiPb = try await provisionV3(
                    baseURL: baseURL,
                    identifier: identifier,
                    clientInfo: v3Info.clientInfo,
                    userAgent: v3Info.userAgent
                )
            }
            
            do {
                let headers = try await requestV3GetHeaders(
                    baseURL: baseURL,
                    identifier: identifier,
                    adiPb: adiPb,
                    clientInfo: v3Info.clientInfo,
                    userAgent: v3Info.userAgent
                )
                return headers
            } catch let err as NSError where err.domain == "AnisetteV3NeedsProvision" {
                NSLog("[Anisette V3] ⚠️ 现有 adi.pb 需要刷新激活 (%@)，正在自动重新执行 V3 Provisioning...", err.localizedDescription)
                let freshAdi = try await provisionV3(
                    baseURL: baseURL,
                    identifier: identifier,
                    clientInfo: v3Info.clientInfo,
                    userAgent: v3Info.userAgent
                )
                return try await requestV3GetHeaders(
                    baseURL: baseURL,
                    identifier: identifier,
                    adiPb: freshAdi,
                    clientInfo: v3Info.clientInfo,
                    userAgent: v3Info.userAgent
                )
            }
        }
        
        // 🌟 2. 兼容回退：传统 Anisette V1 GET 根路径
        guard let url = URL(string: baseURL) else {
            throw NSError(domain: "AnisetteError", code: 400, userInfo: [NSLocalizedDescriptionKey: "无效的 Anisette 服务器 URL: \(baseURL)"])
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        
        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw NSError(domain: "AnisetteError", code: 500, userInfo: [NSLocalizedDescriptionKey: "非法的服务器响应"])
            }
            
            if (200...299).contains(httpResponse.statusCode) {
                if let jsonHeaders = try? parseHeadersFromJSON(data) {
                    return jsonHeaders
                }
                let headerFields = parseHeadersFromHTTPFields(httpResponse.allHeaderFields)
                if !headerFields.isEmpty {
                    return headerFields
                }
            }
            throw NSError(domain: "AnisetteError", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "服务器返回异常状态码: \(httpResponse.statusCode)"])
        } catch {
            throw NSError(domain: "AnisetteError", code: 502, userInfo: [NSLocalizedDescriptionKey: "连接 Anisette 服务器失败: \(error.localizedDescription)"])
        }
    }
    
    /// 自动探测并拉取服务器声明的原生匹配客户端特征 (Client Info & User Agent)
    public func fetchRemoteClientInfo(serverURLString: String) async throws -> (clientInfo: String, userAgent: String) {
        let baseURL = normalizeBaseURL(serverURLString)
        
        // 1. 优先从 /v3/client_info 端点轻量拉取（不会触发 V1 的随机重新 Provisioning）
        if let v3Info = await fetchV3ClientInfo(baseURL: baseURL) {
            return v3Info
        }
        
        // 2. 备用：从标准 Anisette 服务根端点读取
        if let headers = try? await fetchAnisetteHeaders(serverURLString: serverURLString) {
            let serverClientInfo = headers["X-MMe-Client-Info"] ?? headers["deviceDescription"]
            let serverUA = headers["User-Agent"]
            if let cInfo = serverClientInfo, !cInfo.isEmpty {
                return (cInfo, serverUA ?? AutoSignConfig.defaultUserAgent)
            }
        }
        
        return (AutoSignConfig.defaultClientInfo, AutoSignConfig.defaultUserAgent)
    }
    
    // MARK: - 私有解析辅助
    
    private func parseHeadersFromJSON(_ data: Data) throws -> [String: String]? {
        guard let json = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return nil
        }
        
        var result: [String: String] = [:]
        for (key, value) in json {
            if let stringValue = value as? String {
                result[key] = stringValue
            } else if let numberValue = value as? NSNumber {
                result[key] = numberValue.stringValue
            }
        }
        
        if result[Headers.machineID] != nil || result["X-Apple-I-MD"] != nil {
            return result
        }
        return nil
    }
    
    private func parseHeadersFromHTTPFields(_ fields: [AnyHashable: Any]) -> [String: String] {
        var result: [String: String] = [:]
        let keysToCheck = [
            Headers.machineID,
            Headers.oneTimePassword,
            Headers.routingInfo,
            Headers.localUserID,
            Headers.serialNumber,
            "X-MMe-Client-Info",
            "User-Agent"
        ]
        
        for (k, v) in fields {
            if let keyStr = k as? String, let valStr = v as? String {
                for targetKey in keysToCheck {
                    if keyStr.caseInsensitiveCompare(targetKey) == .orderedSame {
                        result[targetKey] = valStr
                    }
                }
            }
        }
        return result
    }
}
