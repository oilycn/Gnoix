import SwiftUI
import UIKit

/// 手动添加 / 编辑代理节点（参考小火箭节点编辑布局：基础信息、协议凭据、传输层、TLS/Reality 分组）。
struct ProxyNodeEditorView: View {
    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject private var manager = ProxyVPNManager.shared

    private let editingID: String?
    private let editingSubscriptionID: String?

    @State private var draft: ProxyNode
    @State private var portText: String
    @State private var alterIDText: String
    @State private var alpnText: String
    @State private var upMbpsText: String
    @State private var downMbpsText: String
    @State private var errorMessage: String?

    init(node: ProxyNode? = nil) {
        let base: ProxyNode
        if let node {
            base = node
        } else {
            base = ProxyNode(
                name: "",
                protocolType: .vless,
                server: "",
                port: 443,
                packetEncoding: "xudp"
            )
        }
        self.editingID = node?.id
        self.editingSubscriptionID = node?.subscriptionID
        self._draft = State(initialValue: base)
        self._portText = State(initialValue: String(base.port > 0 ? base.port : 443))
        self._alterIDText = State(initialValue: String(base.alterID ?? 0))
        self._alpnText = State(initialValue: base.tls.alpn.joined(separator: ","))
        self._upMbpsText = State(initialValue: base.upMbps.map(String.init) ?? "")
        self._downMbpsText = State(initialValue: base.downMbps.map(String.init) ?? "")
    }

    private var isEditing: Bool { editingID != nil }

    private var supportsTransport: Bool {
        switch draft.protocolType {
        case .vless, .vmess, .trojan: return true
        default: return false
        }
    }

    private var requiresUUID: Bool {
        switch draft.protocolType {
        case .vless, .vmess, .tuic: return true
        default: return false
        }
    }

    private var requiresPassword: Bool {
        switch draft.protocolType {
        case .trojan, .shadowsocks, .hysteria2: return true
        default: return false
        }
    }

    private var showsUserPassword: Bool {
        draft.protocolType == .socks || draft.protocolType == .http
    }

    /// Shadowsocks 与 SOCKS 在 sing-box 中不支持 TLS；HTTP 支持 HTTPS 代理，其余代理支持 TLS/QUIC。
    private var supportsTLS: Bool {
        draft.protocolType != .shadowsocks && draft.protocolType != .socks
    }

    private var transportOptions: [String] {
        var options = ["tcp", "ws", "grpc", "http", "httpupgrade"]
        let current = draft.transport.type.lowercased()
        if !current.isEmpty, !options.contains(current) {
            options.append(current)
        }
        return options
    }

    private var fingerprintOptions: [String] {
        var options = ["", "chrome", "firefox", "safari", "ios", "random", "edge", "360", "qq"]
        if let current = draft.tls.fingerprint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !current.isEmpty, !options.contains(current) {
            options.append(current)
        }
        return options
    }

    private var ssMethodOptions: [String] {
        // 与 sing-box 支持的 AEAD / Shadowsocks-2022 加密方式保持一致
        var options = [
            "aes-256-gcm",
            "aes-128-gcm",
            "chacha20-ietf-poly1305",
            "xchacha20-ietf-poly1305",
            "2022-blake3-aes-128-gcm",
            "2022-blake3-aes-256-gcm",
            "2022-blake3-chacha20-poly1305",
            "none"
        ]
        if let current = draft.method?.trimmingCharacters(in: .whitespacesAndNewlines),
           !current.isEmpty, !options.contains(current) {
            options.insert(current, at: 0)
        }
        return options
    }

    private var vmessSecurityOptions: [String] {
        var options = ["auto", "aes-128-gcm", "chacha20-poly1305", "none", "zero"]
        if let current = draft.method?.trimmingCharacters(in: .whitespacesAndNewlines),
           !current.isEmpty, !options.contains(current) {
            options.insert(current, at: 0)
        }
        return options
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 14) {
                    basicInfoCard

                    credentialCard

                    if supportsTransport {
                        transportCard
                    }

                    if supportsTLS {
                        tlsCard
                    }

                    if draft.protocolType == .hysteria2 {
                        extraProtocolCard
                    } else if draft.protocolType == .tuic {
                        tuicExtraCard
                    } else if draft.protocolType == .vless || draft.protocolType == .vmess {
                        flowExtraCard
                    }

                    if let errorMessage, !errorMessage.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text(errorMessage)
                                .font(.system(size: 12.5))
                                .foregroundColor(.secondary)
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .background(Color.orange.opacity(0.10))
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }

                    Button(action: saveNode) {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                            Text(isEditing ? "保存修改" : "添加节点")
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Color.accentColor)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(GnoixPressButtonStyle())
                }
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 30)
            }
            .gnoixAmbientBackground()
            .navigationTitle(isEditing ? "编辑节点" : "添加节点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") {
                        saveNode()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
        }
        .navigationViewStyle(.stack)
        .onChange(of: draft.protocolType) { _ in
            applyProtocolDefaults()
        }
    }

    // MARK: - 分组卡片

    private var basicInfoCard: some View {
        GnoixGroupedCard(title: "基础信息") {
            fieldRow(title: "名称", text: $draft.name, placeholder: "如 香港 01 / 留空自动生成")
            GnoixRowDivider(leadingInset: 14)
            HStack {
                Text("协议")
                    .font(.system(size: 14))
                    .foregroundColor(.primary)
                Spacer()
                Picker("协议", selection: $draft.protocolType) {
                    ForEach(ProxyProtocol.allCases) { proto in
                        Text(proto.badgeTitle).tag(proto)
                    }
                }
                .pickerStyle(.menu)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            GnoixRowDivider(leadingInset: 14)
            fieldRow(title: "服务器", text: $draft.server, placeholder: "域名或 IP 地址", keyboard: .URL)
            GnoixRowDivider(leadingInset: 14)
            fieldRow(title: "端口", text: $portText, placeholder: "443", keyboard: .numberPad)
        }
    }

    @ViewBuilder
    private var credentialCard: some View {
        GnoixGroupedCard(title: "认证凭据") {
            if requiresUUID {
                fieldRow(title: "UUID", text: optionalText(\.uuid), placeholder: "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx")
            }
            if draft.protocolType == .vmess {
                if requiresUUID { GnoixRowDivider(leadingInset: 14) }
                menuRow(title: "加密方式", selection: Binding(
                    get: { draft.method ?? "auto" },
                    set: { draft.method = $0 }
                ), options: vmessSecurityOptions)
                GnoixRowDivider(leadingInset: 14)
                fieldRow(title: "Alter ID", text: $alterIDText, placeholder: "0", keyboard: .numberPad)
            }
            if draft.protocolType == .shadowsocks {
                menuRow(title: "加密方式", selection: Binding(
                    get: { draft.method ?? "aes-256-gcm" },
                    set: { draft.method = $0 }
                ), options: ssMethodOptions)
            }
            if requiresPassword {
                if requiresUUID || draft.protocolType == .shadowsocks || draft.protocolType == .vmess {
                    GnoixRowDivider(leadingInset: 14)
                }
                fieldRow(title: "密码", text: optionalText(\.password), placeholder: "节点密码")
            }
            if showsUserPassword {
                fieldRow(title: "用户名", text: optionalText(\.username), placeholder: "可选")
                GnoixRowDivider(leadingInset: 14)
                fieldRow(title: "密码", text: optionalText(\.password), placeholder: "可选")
            }
            if draft.protocolType == .tuic {
                GnoixRowDivider(leadingInset: 14)
                fieldRow(title: "密码", text: optionalText(\.password), placeholder: "可选 / TUIC token")
            }
        }
    }

    private var transportCard: some View {
        GnoixGroupedCard(title: "传输层") {
            menuRow(title: "传输方式", selection: Binding(
                get: { draft.transport.type.lowercased().isEmpty ? "tcp" : draft.transport.type.lowercased() },
                set: { draft.transport.type = $0 }
            ), options: transportOptions)

            let type = draft.transport.type.lowercased()
            if type == "ws" || type == "http" || type == "httpupgrade" {
                GnoixRowDivider(leadingInset: 14)
                fieldRow(title: "Host", text: optionalText(\.transport.host), placeholder: "伪装域名（可选）")
                GnoixRowDivider(leadingInset: 14)
                fieldRow(title: "Path", text: optionalText(\.transport.path), placeholder: type == "ws" ? "/ws" : "/")
            } else if type == "grpc" {
                GnoixRowDivider(leadingInset: 14)
                fieldRow(title: "Service Name", text: optionalText(\.transport.serviceName), placeholder: "gRPC 服务名（可选）")
            }
        }
    }

    private var tlsCard: some View {
        GnoixGroupedCard(title: "TLS / 安全") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("启用 TLS")
                        .font(.system(size: 14))
                        .foregroundColor(.primary)
                    if draft.protocolType == .trojan || draft.protocolType == .hysteria2 || draft.protocolType == .tuic {
                        Text("该协议强制启用 TLS")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { draft.tls.enabled },
                    set: { draft.tls.enabled = $0 }
                ))
                .labelsHidden()
                .disabled(draft.protocolType == .trojan || draft.protocolType == .hysteria2 || draft.protocolType == .tuic)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if draft.tls.enabled || draft.protocolType == .trojan || draft.protocolType == .hysteria2 || draft.protocolType == .tuic {
                GnoixRowDivider(leadingInset: 14)
                fieldRow(title: "SNI / Peer", text: optionalText(\.tls.serverName), placeholder: "TLS 域名（留空用服务器地址）")
                GnoixRowDivider(leadingInset: 14)
                HStack {
                    Text("允许不安全证书")
                        .font(.system(size: 14))
                        .foregroundColor(.primary)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { draft.tls.allowInsecure },
                        set: { draft.tls.allowInsecure = $0 }
                    ))
                    .labelsHidden()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                GnoixRowDivider(leadingInset: 14)
                fieldRow(title: "ALPN", text: $alpnText, placeholder: "h2,http/1.1（逗号分隔）")
                GnoixRowDivider(leadingInset: 14)
                menuRow(title: "uTLS 指纹", selection: Binding(
                    get: { draft.tls.fingerprint ?? "" },
                    set: { draft.tls.fingerprint = $0.isEmpty ? nil : $0 }
                ), options: fingerprintOptions, optionTitle: { $0.isEmpty ? "不指定" : $0 })

                if draft.protocolType == .vless {
                    GnoixRowDivider(leadingInset: 14)
                    fieldRow(title: "Reality 公钥", text: optionalText(\.tls.realityPublicKey), placeholder: "pbk（可选）")
                    GnoixRowDivider(leadingInset: 14)
                    fieldRow(title: "Reality ShortID", text: optionalText(\.tls.realityShortID), placeholder: "sid（可选）")
                }
            }
        }
    }

    private var extraProtocolCard: some View {
        GnoixGroupedCard(title: "Hysteria2 参数") {
            fieldRow(title: "混淆类型", text: optionalText(\.obfsType), placeholder: "salamander（可选）")
            GnoixRowDivider(leadingInset: 14)
            fieldRow(title: "混淆密码", text: optionalText(\.obfsPassword), placeholder: "可选")
            GnoixRowDivider(leadingInset: 14)
            fieldRow(title: "上行 Mbps", text: $upMbpsText, placeholder: "可选", keyboard: .numberPad)
            GnoixRowDivider(leadingInset: 14)
            fieldRow(title: "下行 Mbps", text: $downMbpsText, placeholder: "可选", keyboard: .numberPad)
        }
    }

    private var tuicExtraCard: some View {
        GnoixGroupedCard(title: "TUIC 参数") {
            menuRow(title: "拥塞控制", selection: Binding(
                get: { draft.congestionControl ?? "bbr" },
                set: { draft.congestionControl = $0 }
            ), options: ["bbr", "cubic", "new_reno"])
            GnoixRowDivider(leadingInset: 14)
            menuRow(title: "UDP Relay", selection: Binding(
                get: { draft.udpRelayMode ?? "native" },
                set: { draft.udpRelayMode = $0 }
            ), options: ["native", "quic"])
            GnoixRowDivider(leadingInset: 14)
            HStack {
                Text("0-RTT 握手")
                    .font(.system(size: 14))
                    .foregroundColor(.primary)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { draft.zeroRTTHandshake ?? false },
                    set: { draft.zeroRTTHandshake = $0 }
                ))
                .labelsHidden()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
    }

    private var flowExtraCard: some View {
        GnoixGroupedCard(title: "高级参数") {
            if draft.protocolType == .vless {
                fieldRow(title: "Flow", text: optionalText(\.flow), placeholder: "xtls-rprx-vision（可选）")
                GnoixRowDivider(leadingInset: 14)
                fieldRow(title: "Packet Encoding", text: optionalText(\.packetEncoding), placeholder: "xudp / packetaddr")
            } else {
                Text("VMess 节点无需 Flow 参数")
                    .font(.system(size: 12.5))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
        }
    }

    // MARK: - 行组件与绑定

    private func fieldRow(
        title: String,
        text: Binding<String>,
        placeholder: String = "",
        keyboard: UIKeyboardType = .default
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 14))
                .foregroundColor(.primary)
                .frame(minWidth: 76, alignment: .leading)
            TextField(placeholder, text: text)
                .font(.system(size: 13.5, design: .monospaced))
                .multilineTextAlignment(.trailing)
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func menuRow<T: Hashable>(
        title: String,
        selection: Binding<T>,
        options: [T],
        optionTitle: @escaping (T) -> String = { String(describing: $0) }
    ) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 14))
                .foregroundColor(.primary)
            Spacer()
            Picker(title, selection: selection) {
                ForEach(options, id: \.self) { option in
                    Text(optionTitle(option)).tag(option)
                }
            }
            .pickerStyle(.menu)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func optionalText(_ keyPath: WritableKeyPath<ProxyNode, String?>) -> Binding<String> {
        Binding(
            get: { draft[keyPath: keyPath] ?? "" },
            set: { draft[keyPath: keyPath] = $0.isEmpty ? nil : $0 }
        )
    }

    // MARK: - 逻辑

    private func applyProtocolDefaults() {
        switch draft.protocolType {
        case .trojan:
            draft.tls.enabled = true
        case .hysteria2, .tuic:
            draft.tls.enabled = true
            if draft.port <= 0 { portText = "443" }
        case .shadowsocks:
            if (draft.method ?? "").isEmpty { draft.method = "aes-256-gcm" }
        case .vmess:
            if (draft.method ?? "").isEmpty { draft.method = "auto" }
            if draft.tls.enabled == false, draft.tls.serverName == nil {
                draft.tls.serverName = nil
            }
        case .vless:
            if (draft.packetEncoding ?? "").isEmpty { draft.packetEncoding = "xudp" }
        default:
            break
        }
    }

    private func saveNode() {
        errorMessage = nil
        var node = draft

        node.server = node.server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !node.server.isEmpty else {
            errorMessage = "请填写服务器地址"
            return
        }
        guard let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(port) else {
            errorMessage = "端口需为 1 ~ 65535 的数字"
            return
        }
        node.port = port

        let cleanName = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
        node.name = cleanName.isEmpty ? "\(node.server):\(node.port)" : cleanName

        node.uuid = trimmedOptional(node.uuid)
        node.password = trimmedOptional(node.password)
        node.username = trimmedOptional(node.username)
        node.method = trimmedOptional(node.method)
        node.flow = trimmedOptional(node.flow)
        node.packetEncoding = trimmedOptional(node.packetEncoding)
        node.obfsType = trimmedOptional(node.obfsType)
        node.obfsPassword = trimmedOptional(node.obfsPassword)
        node.congestionControl = trimmedOptional(node.congestionControl)
        node.udpRelayMode = trimmedOptional(node.udpRelayMode)
        node.transport.type = node.transport.type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        node.transport.host = trimmedOptional(node.transport.host)
        node.transport.path = trimmedOptional(node.transport.path)
        node.transport.serviceName = trimmedOptional(node.transport.serviceName)
        node.tls.serverName = trimmedOptional(node.tls.serverName)
        node.tls.fingerprint = trimmedOptional(node.tls.fingerprint)
        node.tls.realityPublicKey = trimmedOptional(node.tls.realityPublicKey)
        node.tls.realityShortID = trimmedOptional(node.tls.realityShortID)
        node.tls.alpn = alpnText
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        node.alterID = max(0, Int(alterIDText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0)
        node.upMbps = Int(upMbpsText.trimmingCharacters(in: .whitespacesAndNewlines))
        node.downMbps = Int(downMbpsText.trimmingCharacters(in: .whitespacesAndNewlines))

        if node.protocolType == .trojan || node.protocolType == .hysteria2 || node.protocolType == .tuic {
            node.tls.enabled = true
        } else if node.protocolType == .shadowsocks || node.protocolType == .socks {
            node.tls.enabled = false
        }
        if node.protocolType == .vless,
           let pbk = node.tls.realityPublicKey, !pbk.isEmpty {
            node.tls.enabled = true
            if (node.tls.fingerprint ?? "").isEmpty {
                node.tls.fingerprint = "chrome"
            }
        }

        switch node.protocolType {
        case .vless, .vmess:
            guard let uuid = node.uuid, !uuid.isEmpty else {
                errorMessage = "请填写 UUID"
                return
            }
        case .tuic:
            guard let uuid = node.uuid, !uuid.isEmpty else {
                errorMessage = "请填写 UUID"
                return
            }
            guard let pwd = node.password, !pwd.isEmpty else {
                errorMessage = "请填写 TUIC 密码"
                return
            }
        case .trojan, .hysteria2:
            guard let pwd = node.password, !pwd.isEmpty else {
                errorMessage = "请填写节点密码"
                return
            }
        case .shadowsocks:
            guard let method = node.method, !method.isEmpty else {
                errorMessage = "请填写或选择 Shadowsocks 加密方式"
                return
            }
            guard let pwd = node.password, !pwd.isEmpty else {
                errorMessage = "请填写 Shadowsocks 密码"
                return
            }
        case .socks, .http:
            break
        }

        if node.protocolType == .vless,
           let pbk = node.tls.realityPublicKey, !pbk.isEmpty,
           (node.tls.fingerprint ?? "").isEmpty {
            node.tls.fingerprint = "chrome"
        }

        // 配置变更后清空旧测速结果（第一/第二延迟及失败标记），避免展示过期延迟
        node.lastLatencyMs = nil
        node.lastLatencyFailed = nil
        node.lastURLTestLatencyMs = nil
        node.lastURLTestFailed = nil
        node.lastTestedAt = nil

        if let originalID = editingID {
            node.id = originalID
            if let originalSub = editingSubscriptionID {
                node.subscriptionID = originalSub
            }
            manager.updateNode(node)
        } else {
            node.id = UUID().uuidString
            node.subscriptionID = nil
            manager.addNode(node)
        }
        presentationMode.wrappedValue.dismiss()
    }

    private func trimmedOptional(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
