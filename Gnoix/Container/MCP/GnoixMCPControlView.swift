import SwiftUI

public struct GnoixMCPControlView: View {
    @ObservedObject var mcpServer = GnoixMCPServer.shared
    @Environment(\.dismiss) private var dismiss
    
    @State private var showingCopiedAlert = false
    @State private var copiedTextDescription = ""
    @State private var editPortText: String = ""
    @State private var showingPortAlert = false
    @State private var showingToken = false
    @State private var showingRegenerateConfirm = false
    
    public init() {}
    
    public var body: some View {
        NavigationView {
            List {
                // 服务状态卡片
                Section {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill(mcpServer.isRunning ? Color.green.opacity(0.18) : Color.secondary.opacity(0.15))
                                    .frame(width: 44, height: 44)
                                Image(systemName: mcpServer.isRunning ? "bolt.horizontal.fill" : "bolt.slash.fill")
                                    .font(.system(size: 20))
                                    .foregroundColor(mcpServer.isRunning ? .green : .secondary)
                            }
                            
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("MCP 智能调试协议")
                                        .font(.system(size: 16, weight: .bold))
                                    
                                    Circle()
                                        .fill(mcpServer.isRunning ? Color.green : Color.red.opacity(0.8))
                                        .frame(width: 8, height: 8)
                                }
                                
                                Text(mcpServer.isRunning ? "监听中 · 端口 \(mcpServer.port)" : "服务已停止")
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                            }
                            
                            Spacer()
                            
                            Toggle("", isOn: Binding(
                                get: { mcpServer.isRunning },
                                set: { newValue in
                                    if newValue {
                                        mcpServer.start()
                                    } else {
                                        mcpServer.stop()
                                    }
                                }
                            ))
                            .labelsHidden()
                        }
                        
                        if mcpServer.isRunning {
                            Divider()
                            
                            VStack(alignment: .leading, spacing: 8) {
                                Text("端点接入地址 (LAN / Tailscale / 本地)")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(.secondary)
                                
                                HStack {
                                    Text("http://\(mcpServer.localIP):\(mcpServer.port)/mcp")
                                        .font(.system(size: 13, design: .monospaced))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                    Spacer()
                                    Button {
                                        copyToClipboard("http://\(mcpServer.localIP):\(mcpServer.port)/mcp", label: "端点 URL")
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                            .font(.system(size: 13))
                                            .foregroundColor(.accentColor)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(10)
                                .background(Color(UIColor.tertiarySystemFill))
                                .cornerRadius(8)
                                
                                if mcpServer.bindIPs.count > 1 {
                                    Text("选择端点 IP（监听全部地址，选择只影响展示/复制）")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 8) {
                                            ForEach(mcpServer.bindIPs, id: \.self) { ip in
                                                Button {
                                                    mcpServer.selectIP(ip)
                                                } label: {
                                                    Text(ip)
                                                        .font(.system(size: 12, design: .monospaced))
                                                        .padding(.horizontal, 10)
                                                        .padding(.vertical, 6)
                                                        .background(ip == mcpServer.localIP ? Color.accentColor : Color(UIColor.tertiarySystemFill))
                                                        .foregroundColor(ip == mcpServer.localIP ? .white : .primary)
                                                        .cornerRadius(14)
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        }
                                    }
                                }

                                ForEach(mcpServer.interfaceDump, id: \.self) { line in
                                    Text(line)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }

                                Text("需在请求头携带 Authorization: Bearer 令牌，否则返回 401")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 6)
                } header: {
                    Text("服务控制与状态")
                }
                
                // 访问令牌（所有请求强制校验）
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(showingToken ? mcpServer.accessToken : String(repeating: "•", count: 24))
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                                .textSelection(.enabled)
                            Spacer()
                            Button {
                                showingToken.toggle()
                            } label: {
                                Image(systemName: showingToken ? "eye.slash" : "eye")
                                    .font(.system(size: 13))
                                    .foregroundColor(.accentColor)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(UIColor.tertiarySystemFill))
                        .cornerRadius(8)
                        
                        HStack(spacing: 10) {
                            Button {
                                copyToClipboard(mcpServer.accessToken, label: "访问令牌")
                            } label: {
                                Label("复制令牌", systemImage: "doc.on.doc")
                                    .font(.system(size: 12.5))
                            }
                            .buttonStyle(.borderless)
                            
                            Button(role: .destructive) {
                                showingRegenerateConfirm = true
                            } label: {
                                Label("重置令牌", systemImage: "arrow.clockwise")
                                    .font(.system(size: 12.5))
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("访问令牌")
                } footer: {
                    Text("所有 MCP 请求都必须在请求头携带 Authorization: Bearer <令牌>，未携带将返回 401。重置令牌后，已接入的 AI 客户端需要重新复制下面的配置。")
                        .font(.system(size: 11.5))
                }
                
                // 智能体一键接入配置
                Section {
                    Button {
                        if let data = try? JSONSerialization.data(withJSONObject: mcpServer.generateClaudeAndCursorConfig(), options: [.prettyPrinted]),
                           let str = String(data: data, encoding: .utf8) {
                            copyToClipboard(str, label: "Cursor / Claude Desktop 配置 JSON")
                        }
                    } label: {
                        HStack {
                            Image(systemName: "cursorarrow.rays")
                                .foregroundColor(.indigo)
                                .font(.system(size: 16))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("复制 Cursor / Claude Desktop 配置")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(.primary)
                                Text("直接粘贴到 mcpServers 配置即可建立直连")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                    
                    Button {
                        copyToClipboard(mcpServer.generateBridgeCLIConfig(), label: "Stdio 终端代理脚本配置")
                    } label: {
                        HStack {
                            Image(systemName: "terminal.fill")
                                .foregroundColor(.teal)
                                .font(.system(size: 16))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("复制 Stdio 终端 Bridge 代理配置")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(.primary)
                                Text("配合 scripts/gnoix_mcp_bridge.py 接入标准 CLI")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                    
                    Button {
                        editPortText = "\(mcpServer.port)"
                        showingPortAlert = true
                    } label: {
                        HStack {
                            Image(systemName: "number.square")
                                .foregroundColor(.orange)
                                .font(.system(size: 16))
                            Text("修改监听端口")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(.primary)
                            Spacer()
                            Text("\(mcpServer.port)")
                                .font(.system(size: 14))
                                .foregroundColor(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.secondary.opacity(0.5))
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("AI 智能体接入配置")
                } footer: {
                    Text("支持 Claude Desktop、Cursor、Antigravity 与各类兼容 MCP 2024-11-05 协议的 AI 助手。AI 可执行插件启停、日志排查、代码签名验证、崩溃定位与 Mach-O 结构深度分析。")
                        .font(.system(size: 11.5))
                }
                
                // 实时审计日志
                Section {
                    if mcpServer.auditLogs.isEmpty {
                        HStack {
                            Spacer()
                            Text("暂无 AI 调试调用记录")
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                                .padding(.vertical, 12)
                            Spacer()
                        }
                    } else {
                        ForEach(mcpServer.auditLogs) { log in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(log.method)
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(log.isError ? Color.red.opacity(0.15) : Color.blue.opacity(0.15))
                                        .foregroundColor(log.isError ? .red : .blue)
                                        .cornerRadius(4)
                                    
                                    if let tool = log.toolName {
                                        Text(tool)
                                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                            .foregroundColor(.primary)
                                    }
                                    
                                    Spacer()
                                    
                                    Text(formatDate(log.timestamp))
                                        .font(.system(size: 10.5))
                                        .foregroundColor(.secondary)
                                }
                                
                                Text(log.summary)
                                    .font(.system(size: 12))
                                    .foregroundColor(log.isError ? .red : .secondary)
                                    .lineLimit(2)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                } header: {
                    HStack {
                        Text("AI 调试调用审计日志")
                        Spacer()
                        if !mcpServer.auditLogs.isEmpty {
                            Button("清空") {
                                mcpServer.clearAuditLogs()
                            }
                            .font(.system(size: 11.5))
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("AI 插件调试 (MCP)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
            }
            .alert("已复制 \(copiedTextDescription) 到剪贴板", isPresented: $showingCopiedAlert) {
                Button("好", role: .cancel) {}
            }
            .alert("修改 MCP 监听端口", isPresented: $showingPortAlert) {
                TextField("端口号 (1024-65535)", text: $editPortText)
                    .keyboardType(.numberPad)
                Button("确定") {
                    if let p = UInt16(editPortText), p >= 1024 {
                        mcpServer.setPort(p)
                    }
                }
                Button("取消", role: .cancel) {}
            }
            .alert("重置访问令牌？", isPresented: $showingRegenerateConfirm) {
                Button("重置", role: .destructive) {
                    mcpServer.regenerateAccessToken()
                    showingToken = false
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("重置后所有已接入的 AI 客户端都会立刻失去访问权限，需要重新复制配置。")
            }
        }
    }
    
    private func copyToClipboard(_ content: String, label: String) {
        UIPasteboard.general.string = content
        copiedTextDescription = label
        showingCopiedAlert = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
    
    private func formatDate(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: date)
    }
}
