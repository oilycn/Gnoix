//
//  BugReportSheetView.swift
//  Gnoix
//
//  APP 内一键反馈 BUG 交互弹窗：
//  支持文字描述、分类筛选、自动打包附带系统运行与闪退日志，一键直传 R2 供排障与修复。
//

import SwiftUI
import GnoixPluginKit

public struct BugReportSheetView: View {
    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject private var logManager = SystemLogManager.shared
    
    @State private var selectedCategory: String = "运行闪退 / 崩溃"
    @State private var descriptionText: String = ""
    @State private var contactText: String = ""
    @State private var includeLogs: Bool = true
    
    @State private var isSubmitting: Bool = false
    @State private var submitSuccess: Bool = false
    @State private var submittedReportID: String = ""
    @State private var errorMessage: String? = nil
    @State private var showingCopiedNotice: Bool = false
    
    private let categories = [
        "运行闪退 / 崩溃",
        "沙盒容器 / 启动卡顿",
        "证书自签 / 安装失败",
        "插件加载 / 注入失效",
        "界面交互 / 功能建议",
        "其他问题"
    ]
    
    public init() {}
    
    public var body: some View {
        NavigationView {
            ZStack {
                Color(UIColor.systemGroupedBackground)
                    .ignoresSafeArea()
                
                if submitSuccess {
                    successView
                } else {
                    formContent
                }
            }
            .navigationTitle("反馈 BUG / 问题提报")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(submitSuccess ? "关闭" : "取消") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
                
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !submitSuccess {
                        Button {
                            submitReport()
                        } label: {
                            if isSubmitting {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle())
                            } else {
                                Text("提交")
                                    .fontWeight(.bold)
                            }
                        }
                        .disabled(isSubmitting || descriptionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .overlay(
                Group {
                    if showingCopiedNotice {
                        Text("已复制报告编号")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(Color.black.opacity(0.85))
                            .cornerRadius(20)
                            .transition(.opacity.combined(with: .scale))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: showingCopiedNotice)
            )
        }
    }
    
    // MARK: - 主表单视图
    private var formContent: some View {
        ScrollView {
            VStack(spacing: 16) {
                // 1. 闪退现场检测卡片 (如果存在)
                if logManager.hasLastCrash, let crashText = logManager.lastCrashDetails {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.red)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("已捕获上次异常闪退现场")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundColor(.red)
                            Text(crashText.components(separatedBy: "\n").first ?? crashText)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(2)
                            Text("💡 提交时将自动附带崩溃堆栈与上下文日志，便于精准排查定位。")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(12)
                    .background(Color.red.opacity(0.08))
                    .cornerRadius(12)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.red.opacity(0.2), lineWidth: 1)
                    )
                }
                
                // 2. 问题分类选择
                VStack(alignment: .leading, spacing: 8) {
                    Text("问题分类")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 4)
                    
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(categories, id: \.self) { cat in
                                Button {
                                    selectedCategory = cat
                                } label: {
                                    Text(cat)
                                        .font(.system(size: 13, weight: selectedCategory == cat ? .semibold : .regular))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(selectedCategory == cat ? Color.accentColor : Color(UIColor.secondarySystemGroupedBackground))
                                        .foregroundColor(selectedCategory == cat ? .white : .primary)
                                        .cornerRadius(16)
                                        .shadow(color: Color.black.opacity(selectedCategory == cat ? 0.08 : 0.02), radius: 2)
                                }
                            }
                        }
                        .padding(.horizontal, 4)
                    }
                }
                
                // 3. 问题详细描述输入框
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("问题描述")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("\(descriptionText.count) 字")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary.opacity(0.8))
                    }
                    .padding(.horizontal, 4)
                    
                    ZStack(alignment: .topLeading) {
                        if descriptionText.isEmpty {
                            Text("请详细描述您遇到的问题现象、出现频率或复现步骤（如：在沙盒中打开推特卡住 4 秒...）")
                                .font(.system(size: 14))
                                .foregroundColor(Color(UIColor.placeholderText))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 12)
                        }
                        
                        TextEditor(text: $descriptionText)
                            .font(.system(size: 14))
                            .frame(minHeight: 120)
                            .padding(8)
                            .background(Color.clear)
                    }
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(12)
                }
                
                // 4. 联系方式 (选填)
                VStack(alignment: .leading, spacing: 8) {
                    Text("联系方式 (选填)")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 4)
                    
                    TextField("Telegram / 微信 / 邮箱 (便于跟进修复进展)", text: $contactText)
                        .font(.system(size: 14))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(UIColor.secondarySystemGroupedBackground))
                        .cornerRadius(12)
                }
                
                // 5. 附带系统全息日志开关
                VStack(spacing: 8) {
                    Toggle(isOn: $includeLogs) {
                        HStack(spacing: 10) {
                            Image(systemName: "doc.text.fill")
                                .font(.system(size: 16))
                                .foregroundColor(.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("自动附加系统运行日志与诊断")
                                    .font(.system(size: 14, weight: .medium))
                                Text("当前包含 \(logManager.logs.count) 条本地排障追踪及启动黑匣子日志（不包含隐私密码）")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(12)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .cornerRadius(12)
                }
                
                // 6. 错误提示条
                if let err = errorMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundColor(.red)
                        Text(err)
                            .font(.system(size: 12))
                            .foregroundColor(.red)
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                }
                
                // 7. 一键提交大按钮
                Button {
                    submitReport()
                } label: {
                    HStack(spacing: 6) {
                        if isSubmitting {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            Text("正在上传日志与诊断...")
                        } else {
                            Image(systemName: "paperplane.fill")
                            Text("一键提交 BUG 提报")
                        }
                    }
                    .font(.system(size: 15, weight: .bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(descriptionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.gray.opacity(0.4) : Color.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(12)
                    .shadow(color: Color.accentColor.opacity(0.2), radius: 5, y: 3)
                }
                .disabled(isSubmitting || descriptionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .padding(.top, 4)
            }
            .padding(16)
        }
    }
    
    // MARK: - 提交成功视图
    private var successView: some View {
        VStack(spacing: 20) {
            Spacer()
            
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.12))
                    .frame(width: 80, height: 80)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 48))
                    .foregroundColor(.green)
            }
            
            VStack(spacing: 6) {
                Text("BUG 反馈已成功提交！")
                    .font(.system(size: 19, weight: .bold))
                Text("系统运行日志与全息诊断信息已同步归档至云端存储")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            
            VStack(spacing: 10) {
                Text("报告编号")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
                
                HStack(spacing: 8) {
                    Text(submittedReportID)
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundColor(.primary)
                    
                    Button {
                        UIPasteboard.general.string = submittedReportID
                        showingCopiedNotice = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            showingCopiedNotice = false
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "doc.on.doc.fill")
                                .font(.system(size: 11))
                            Text("复制")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.15))
                        .foregroundColor(.accentColor)
                        .cornerRadius(6)
                    }
                }
                .padding(12)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(10)
            }
            .padding(.horizontal, 20)
            
            VStack(spacing: 6) {
                Text("云端排障通道已就绪")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.accentColor)
                Text("全量运行日志与系统诊断数据已上传归档，开发者可直接根据报告编号调取并定位修复。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 16)
            .background(Color.accentColor.opacity(0.08))
            .cornerRadius(12)
            .padding(.horizontal, 20)
            
            Spacer()
            
            Button {
                presentationMode.wrappedValue.dismiss()
            } label: {
                Text("完成")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(Color.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(12)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
    }
    
    // MARK: - 提交动作
    private func submitReport() {
        guard !descriptionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        
        isSubmitting = true
        errorMessage = nil
        
        Task {
            let res = await BugReportService.shared.submitBugReport(
                category: selectedCategory,
                description: descriptionText,
                contact: contactText,
                includeLogs: includeLogs
            )
            
            await MainActor.run {
                self.isSubmitting = false
                if res.success {
                    self.submittedReportID = res.reportId
                    self.submitSuccess = true
                } else {
                    self.errorMessage = res.message
                }
            }
        }
    }
}
