//
//  NonStandardBundleIDConfirmModal.swift
//  Gnoix
//
//  当检测到运行实例 Bundle ID 不规范、需要安装为全新应用时的确认弹窗与操作指引
//

import SwiftUI

@MainActor
public struct NonStandardBundleIDConfirmModal: View {
    public let appName: String
    public let currentBundleID: String
    public let targetBundleID: String
    public let onConfirm: () -> Void
    public let onCancel: () -> Void

    @ObservedObject private var autoSign = AutoSignManager.shared

    public init(
        appName: String = "Gnoix",
        currentBundleID: String? = nil,
        targetBundleID: String? = nil,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.appName = appName
        self.currentBundleID = currentBundleID ?? GnoixHostIdentity.currentBundleID
        self.targetBundleID = targetBundleID ?? GnoixHostIdentity.canonicalBundleID ?? "cn.oily.gnoix.<TeamID>"
        self.onConfirm = onConfirm
        self.onCancel = onCancel
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .center) {
                // 1. 全屏柔和暗调遮罩
                Color.black.opacity(0.48)
                    .ignoresSafeArea()
                    .onTapGesture {
                        onCancel()
                    }

                // 2. 居中高质感模态卡片
                VStack(spacing: 0) {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 16) {
                            // 头部图标与标题
                            VStack(spacing: 8) {
                                ZStack {
                                    Circle()
                                        .fill(LinearGradient(colors: [Color.orange.opacity(0.85), Color.red.opacity(0.85)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                        .frame(width: 58, height: 58)
                                        .shadow(color: Color.orange.opacity(0.35), radius: 10, x: 0, y: 5)

                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.system(size: 26, weight: .bold))
                                        .foregroundColor(.white)
                                }
                                .padding(.top, 14)

                                Text("检测到非规范 Bundle ID 提示")
                                    .font(.system(size: 17, weight: .bold))
                                    .foregroundColor(.primary)

                                Text("新版本将作为独立新应用安装至桌面")
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary)
                            }

                            // 标识符对比区块
                            VStack(spacing: 8) {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 7, height: 7)
                                    Text("当前运行 ID:")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Text(currentBundleID)
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .foregroundColor(.orange)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }

                                Divider()

                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 7, height: 7)
                                    Text("规范安装 ID:")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Text(targetBundleID)
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .foregroundColor(.green)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            .padding(12)
                            .background(Color(UIColor.tertiarySystemGroupedBackground))
                            .cornerRadius(12)

                            // ⚠️ 核心提醒：桌面 3 个自签名额限制（高亮警告卡）
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Image(systemName: "exclamationmark.shield.fill")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundColor(.orange)
                                    Text("特别提醒：桌面 3 个自签应用限制")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundColor(.orange)
                                }

                                Text("免费 Apple ID 受 iOS 限制，主屏幕最多只能同时安装 3 个自签应用。\n\n如果您的桌面上此时已经安装了 3 个自签应用（含当前旧版本），iOS 会因名额超限直接拒绝安装新应用，导致安装失败！")
                                    .font(.system(size: 12))
                                    .foregroundColor(.primary.opacity(0.88))
                                    .lineSpacing(3)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.10))
                            .cornerRadius(12)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(Color.orange.opacity(0.25), lineWidth: 1)
                            )

                            // 💡 您应该怎么做：操作指引
                            VStack(alignment: .leading, spacing: 10) {
                                Text("您应该怎么做：")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.primary)

                                guideStepRow(
                                    step: 1,
                                    title: "检查桌面自签数量并预留名额",
                                    detail: "若桌面已满 3 个自签应用，请先手动卸载一个（长按桌面图标卸载旧版应用或其它不常用自签应用，重要数据请提前导出备份）。"
                                )

                                guideStepRow(
                                    step: 2,
                                    title: "确认名额后继续安装",
                                    detail: "确保桌面自签应用数量少于 3 个后，再点击下方【确认继续安装】按钮。"
                                )

                                guideStepRow(
                                    step: 3,
                                    title: "打开新版应用并迁移数据",
                                    detail: "安装完成后桌面上会出现新图标，直接打开新版即可正常使用（若有旧版备份可在新版中导入数据）。"
                                )
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(UIColor.tertiarySystemGroupedBackground))
                            .cornerRadius(12)
                        }
                        .padding(.horizontal, 18)
                        .padding(.bottom, 12)
                    }
                    .frame(maxHeight: min(geo.size.height - 100, 560))

                    // 底部操作按钮
                    VStack(spacing: 8) {
                        Button {
                            onConfirm()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 15, weight: .bold))
                                Text("确认继续安装")
                                    .font(.system(size: 15, weight: .bold))
                            }
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.accentColor)
                            .cornerRadius(12)
                            .shadow(color: Color.accentColor.opacity(0.3), radius: 6, x: 0, y: 3)
                        }

                        Button {
                            onCancel()
                        } label: {
                            Text("暂不安装，先去清理桌面")
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                                .padding(.vertical, 4)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
                    .padding(.bottom, 16)
                }
                .frame(maxWidth: min(geo.size.width - 36, 375))
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(22)
                .shadow(color: Color.black.opacity(0.25), radius: 25, x: 0, y: 10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func guideStepRow(step: Int, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(step)")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 18, height: 18)
                .background(Color.accentColor)
                .clipShape(Circle())
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.primary)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
