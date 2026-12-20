//
//  AppUpdateModalView.swift
//  Gnoix
//
//  发现新版本时的专属模态卡片，集成更新日志、下载进度与一键 Apple ID 自动重签安装全流程
//

import SwiftUI

public struct AppUpdateModalView: View {
    @ObservedObject var updateService = AppUpdateService.shared
    @Environment(\.presentationMode) var presentationMode
    @State private var showingNonStandardConfirmModal: Bool = false
    
    public init() {}

    private var changelogLines: [String] {
        let raw = updateService.updateInfo?.changelog ?? "包含稳定性提升与功能改进。"
        return raw.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private var changelogHeadline: String? {
        changelogLines.first
    }

    private var changelogRest: [String] {
        Array(changelogLines.dropFirst())
    }

    private var isHeadlineWarning: Bool {
        guard let line = changelogHeadline?.lowercased() else { return false }
        return line.contains("⚠️") || line.contains("旧版") || line.contains("重要") || line.contains("必看") || line.contains("升级")
    }
    
    public var body: some View {
        ZStack {
            Color.black.opacity(0.4)
                .ignoresSafeArea()
                .onTapGesture {
                    if !updateService.isDownloading && !updateService.isSigningAndInstalling {
                        updateService.showingUpdateSheet = false
                    }
                }
            
            VStack(spacing: 0) {
                // MARK: - 1. 顶部插图与标题
                VStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(LinearGradient(colors: [Color.accentColor.opacity(0.85), Color.blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 64, height: 64)
                            .shadow(color: Color.accentColor.opacity(0.35), radius: 10, x: 0, y: 5)
                        
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 28, weight: .bold))
                            .foregroundColor(.white)
                    }
                    .padding(.top, 24)
                    
                    VStack(spacing: 4) {
                        Text(updateService.updateInfo?.isBetaBuild == true ? "发现 Gnoix 测试版更新" : "发现 Gnoix 新版本")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundColor(.primary)
                        
                        if let info = updateService.updateInfo {
                            HStack(spacing: 6) {
                                Text("v\(updateService.currentVersion)")
                                    .font(.system(size: 12, weight: .medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color(UIColor.tertiarySystemFill))
                                    .cornerRadius(6)
                                
                                Image(systemName: "arrow.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundColor(.secondary)
                                
                                Text(info.isBetaBuild ? "v\(info.version) 测试版" : "v\(info.version)")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(info.isBetaBuild ? Color.orange : Color.accentColor)
                                    .cornerRadius(6)
                                
                                Text("(\(info.formattedFileSize))")
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                
                // MARK: - 2. 更新日志卡片
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("更新内容与改进")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.secondary)
                        Spacer()
                        if let dateStr = updateService.updateInfo?.releaseDate, !dateStr.isEmpty {
                            Text(dateStr)
                                .font(.system(size: 11))
                                .foregroundColor(.secondary.opacity(0.8))
                        }
                    }
                    
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if let headline = changelogHeadline {
                                HStack(alignment: .top, spacing: 8) {
                                    if isHeadlineWarning {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.system(size: 15, weight: .bold))
                                            .foregroundColor(.orange)
                                            .padding(.top, 2)
                                    }
                                    Text(headline)
                                        .font(.system(size: 17, weight: .heavy))
                                        .foregroundColor(.primary)
                                        .lineSpacing(4)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(12)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(isHeadlineWarning
                                              ? Color.orange.opacity(0.14)
                                              : Color.accentColor.opacity(0.10))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(
                                            isHeadlineWarning
                                            ? Color.orange.opacity(0.35)
                                            : Color.accentColor.opacity(0.22),
                                            lineWidth: 0.8
                                        )
                                )
                            }
                            if !changelogRest.isEmpty {
                                Text(changelogRest.joined(separator: "\n"))
                                    .font(.system(size: 14))
                                    .foregroundColor(.primary)
                                    .lineSpacing(4)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.bottom, 12)
                            }
                        }
                        .padding(.top, 12)
                    }
                    .frame(maxHeight: 190)
                    .background(Color(UIColor.tertiarySystemGroupedBackground))
                    .cornerRadius(12)
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)

                // GitHub Release 入口：下载源里也会自动加入 GitHub Release 资产与加速线路。
                if let githubURL = updateService.updateInfo?.githubReleaseURL {
                    HStack {
                        Link(destination: githubURL) {
                            HStack(spacing: 5) {
                                Image(systemName: "chevron.left.forwardslash.chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("在 GitHub 查看 Release")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundColor(.accentColor)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                }

                // MARK: - 3. 下载/签名状态进度卡片
                if updateService.isDownloading || updateService.isSigningAndInstalling {
                    VStack(spacing: 8) {
                        if updateService.isDownloading {
                            HStack {
                                HStack(spacing: 4) {
                                    Image(systemName: "bolt.fill")
                                        .font(.system(size: 11))
                                        .foregroundColor(.orange)
                                    Text(updateService.currentLineName)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Button {
                                    updateService.switchToNextLine()
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.system(size: 10, weight: .bold))
                                        Text("切换线路")
                                            .font(.system(size: 11, weight: .medium))
                                    }
                                    .foregroundColor(.accentColor)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.accentColor.opacity(0.12))
                                    .cornerRadius(6)
                                }
                            }
                            
                            ProgressView(value: updateService.downloadProgress, total: 1.0)
                                .progressViewStyle(LinearProgressViewStyle(tint: .accentColor))
                                .scaleEffect(y: 1.2, anchor: .center)
                            
                            HStack {
                                Text(updateService.downloadSpeedText)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text("\(Int(updateService.downloadProgress * 100))%")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(.accentColor)
                            }
                        } else if updateService.isSigningAndInstalling {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    HStack(spacing: 5) {
                                        Image(systemName: "signature")
                                            .font(.system(size: 11, weight: .bold))
                                            .foregroundColor(.purple)
                                        Text(updateService.installStatusText.isEmpty ? "正在自动重新签名与安装..." : updateService.installStatusText)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text("\(Int(updateService.installProgress * 100))%")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundColor(.purple)
                                }
                                
                                ProgressView(value: updateService.installProgress, total: 1.0)
                                    .progressViewStyle(LinearProgressViewStyle(tint: .purple))
                                    .scaleEffect(y: 1.2, anchor: .center)
                                
                                HStack {
                                    Text("使用本机 Apple ID 原生签名与覆盖写入")
                                        .font(.system(size: 10.5))
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    if updateService.installProgress >= 1.0 {
                                        HStack(spacing: 3) {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundColor(.green)
                                            Text("已完成")
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundColor(.green)
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                }
                
                // MARK: - 4. 底部操作按钮
                VStack(spacing: 10) {
                    if updateService.isDownloading {
                        Button {
                            updateService.cancelDownload()
                        } label: {
                            Text("取消下载")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(.red)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.red.opacity(0.12))
                                .cornerRadius(12)
                        }
                    } else if updateService.isSigningAndInstalling {
                        HStack(spacing: 8) {
                            ProgressView()
                                .scaleEffect(0.8)
                            Text(updateService.installProgress >= 1.0 ? "🎉 安装完成，系统即将无缝接管..." : "正在原地自动重签与系统覆盖安装，请勿切出应用...")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(updateService.installProgress >= 1.0 ? .green : .secondary)
                        }
                        .padding(.vertical, 8)
                    } else {
                        Button {
                            if GnoixHostIdentity.isNonStandardIDForNewInstall {
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                                    showingNonStandardConfirmModal = true
                                }
                            } else {
                                updateService.startDownloadAndInstall()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.system(size: 16))
                                Text("立即一键更新")
                                    .font(.system(size: 15.5, weight: .bold))
                            }
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(Color.accentColor)
                            .cornerRadius(12)
                            .shadow(color: Color.accentColor.opacity(0.3), radius: 6, x: 0, y: 3)
                        }
                        
                        HStack(spacing: 20) {
                            Button {
                                updateService.showingUpdateSheet = false
                            } label: {
                                Text("稍后提醒")
                                    .font(.system(size: 13.5))
                                    .foregroundColor(.secondary)
                            }
                            
                            Button {
                                updateService.ignoreCurrentVersion()
                            } label: {
                                Text("忽略此版本")
                                    .font(.system(size: 13.5))
                                    .foregroundColor(.secondary.opacity(0.7))
                            }
                        }
                        .padding(.top, 4)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 22)
            }
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(22)
            .shadow(color: Color.black.opacity(0.18), radius: 24, x: 0, y: 8)
            .padding(.horizontal, 26)
        }
        .overlay {
            if showingNonStandardConfirmModal {
                NonStandardBundleIDConfirmModal(
                    appName: "Gnoix",
                    currentBundleID: GnoixHostIdentity.currentBundleID,
                    targetBundleID: GnoixHostIdentity.canonicalBundleID ?? "cn.oily.gnoix.<TeamID>",
                    onConfirm: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            showingNonStandardConfirmModal = false
                        }
                        updateService.startDownloadAndInstall()
                    },
                    onCancel: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            showingNonStandardConfirmModal = false
                        }
                    }
                )
                .zIndex(1000)
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
        }
    }
}
