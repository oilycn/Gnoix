import SwiftUI

/// 从 URL 下载安装 IPA 的输入弹窗组件
public struct InstallFromURLModal: View {
    @Binding var isPresented: Bool
    let onConfirmURL: (String) -> Void
    
    @State private var inputURL: String = ""
    @FocusState private var isFocused: Bool
    
    public init(isPresented: Binding<Bool>, onConfirmURL: @escaping (String) -> Void) {
        self._isPresented = isPresented
        self.onConfirmURL = onConfirmURL
    }
    
    public var body: some View {
        ZStack {
            Color.black.opacity(0.42)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    isPresented = false
                }
            
            VStack(spacing: 16) {
                // 头部
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(Color.blue.opacity(0.12))
                            .frame(width: 40, height: 40)
                        Image(systemName: "link.badge.plus")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(.blue)
                    }
                    
                    VStack(alignment: .leading, spacing: 2) {
                        Text("从 URL 下载安装")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.primary)
                        Text("支持任意可直连下载的 .ipa 链接")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    
                    Spacer()
                    
                    Button {
                        isPresented = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.secondary)
                            .padding(7)
                            .background(Color(.tertiarySystemFill))
                            .clipShape(Circle())
                    }
                }
                .padding(.horizontal, 2)
                
                // 输入框区域
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "globe")
                            .foregroundColor(.secondary)
                            .font(.system(size: 14))
                        
                        TextField("https://example.com/app.ipa", text: $inputURL)
                            .font(.system(size: 13.5))
                            .keyboardType(.URL)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .focused($isFocused)
                        
                        if !inputURL.isEmpty {
                            Button {
                                inputURL = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                                    .font(.system(size: 14))
                            }
                        }
                    }
                    .padding(12)
                    .background(Color(.secondarySystemGroupedBackground))
                    .cornerRadius(12)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                    
                    // 快捷粘贴剪贴板
                    HStack {
                        Button {
                            if let pasteString = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                               pasteString.hasPrefix("http") {
                                inputURL = pasteString
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "doc.on.clipboard")
                                    .font(.system(size: 11))
                                Text("粘贴剪贴板链接")
                                    .font(.caption2)
                            }
                            .foregroundColor(.blue)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                }
                
                // 确认按键
                Button {
                    let cleaned = inputURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleaned.isEmpty, cleaned.hasPrefix("http://") || cleaned.hasPrefix("https://") else {
                        return
                    }
                    isPresented = false
                    onConfirmURL(cleaned)
                } label: {
                    HStack {
                        Spacer()
                        Text("下一步")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                        Spacer()
                    }
                    .padding(.vertical, 12)
                    .background(
                        (inputURL.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("http") ? Color.blue : Color.gray.opacity(0.4))
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    )
                }
                .disabled(!inputURL.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("http"))
            }
            .padding(18)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color(.systemBackground))
                    .shadow(color: Color.black.opacity(0.24), radius: 24, x: 0, y: 10)
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                    )
            )
            .padding(.horizontal, 28)
        }
        .onAppear {
            if let pasteString = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
               pasteString.hasPrefix("http") && pasteString.lowercased().contains(".ipa") {
                inputURL = pasteString
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                isFocused = true
            }
        }
    }
}
