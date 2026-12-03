import SwiftUI
import UIKit

/// 赞助与支持页面 (直连跳转，不直接展示二维码)
struct SponsorView: View {
    @Environment(\.dismiss) private var dismiss
    
    // 支付数据
    private let alipayQRCodeURL = "https://qr.alipay.com/fkx11275wedvpbkar7kmq44"
    
    @State private var showToast: Bool = false
    @State private var toastMessage: String = ""
    @State private var hasSavedWechatQR: Bool = false
    @State private var showWechatGuideAlert: Bool = false
    @State private var showQRCodeSheet: Bool = false
    @State private var qrSheetImageName: String = "SponsorAlipay"
    @State private var qrSheetTitle: String = "支付宝"
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    // 头部心意致谢卡片
                    headerSection
                        .padding(.top, 10)
                    
                    // 核心直接跳转支付通道卡片列表
                    VStack(spacing: 14) {
                        // 1. 支付宝通道 (推荐：系统级一键秒唤醒付款页)
                        alipayJumpCard
                        
                        // 2. 微信支付通道 (保存赞助码并前往微信)
                        wechatJumpCard
                    }
                    .padding(.horizontal, 20)
                    
                    // 备用二维码查看（默认折叠，需要时按需查看）
                    fallbackSection
                        .padding(.horizontal, 20)
                        .padding(.top, 4)
                    
                    // 底部说明
                    footerNote
                        .padding(.horizontal, 24)
                        .padding(.top, 6)
                        .padding(.bottom, 24)
                }
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("赞助支持")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .fontWeight(.medium)
                }
            }
            // 微信支付指引弹窗
            .alert("前往微信赞助", isPresented: $showWechatGuideAlert) {
                Button("保存并打开微信") {
                    proceedOpenWechat()
                }
                Button("取消", role: .cancel) { }
            } message: {
                Text("因微信官方限制个人码直接调起付款，点击后将自动保存无隐私收款码到相册并打开微信，请在微信中点击右上角「+」->「扫一扫」选取相册图片完成赞助。")
            }
            // 备用二维码预览
            .sheet(isPresented: $showQRCodeSheet) {
                NavigationStack {
                    VStack(spacing: 16) {
                        Image(qrSheetImageName)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 280)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .shadow(color: .black.opacity(0.08), radius: 8, x: 0, y: 3)
                            .padding(.top, 20)
                        
                        Text("使用\(qrSheetTitle)扫一扫完成赞助")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                        
                        Button {
                            if let img = UIImage(named: qrSheetImageName) {
                                UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                                showToastMessage("已保存到相册")
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.down.to.line")
                                Text("保存到相册")
                            }
                            .font(.system(size: 14, weight: .medium))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(Color(.tertiarySystemFill))
                            .clipShape(Capsule())
                        }
                        
                        Spacer()
                    }
                    .padding()
                    .navigationTitle("\(qrSheetTitle)赞助码")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("关闭") {
                                showQRCodeSheet = false
                            }
                        }
                    }
                }
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
            }
            .overlay(alignment: .top) {
                if showToast {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.white)
                        Text(toastMessage)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.85))
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .padding(.top, 16)
                    .zIndex(100)
                }
            }
        }
    }
    
    // MARK: - 头部致谢卡片
    private var headerSection: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [.pink.opacity(0.85), .red], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 62, height: 62)
                    .shadow(color: .red.opacity(0.25), radius: 8, x: 0, y: 4)
                
                Image(systemName: "heart.fill")
                    .font(.system(size: 28))
                    .foregroundColor(.white)
            }
            .padding(.bottom, 4)
            
            Text("请作者喝杯咖啡 ☕️")
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(.primary)
            
            Text("Gnoix 为个人独立开发的免费工具，全程纯净无广告。\n您的每一份支持，都是项目持续维护、开发新功能的最大动力！")
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
                .padding(.horizontal, 24)
        }
        .padding(.vertical, 8)
    }
    
    // MARK: - 支付宝直跳卡片 (推荐 · 一键直接跳转付款页面)
    private var alipayJumpCard: some View {
        Button {
            openAlipayDirectly()
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(Color(red: 0.08, green: 0.49, blue: 0.98).gradient)
                        .frame(width: 50, height: 50)
                        .shadow(color: Color(red: 0.08, green: 0.49, blue: 0.98).opacity(0.28), radius: 6, x: 0, y: 3)
                    
                    Image(systemName: "creditcard.fill")
                        .font(.system(size: 22))
                        .foregroundColor(.white)
                }
                
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("支付宝付款")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.primary)
                        
                        Text("推荐 · 秒直达")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(Color(red: 0.08, green: 0.49, blue: 0.98))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(red: 0.08, green: 0.49, blue: 0.98).opacity(0.12))
                            .clipShape(Capsule())
                    }
                    
                    Text("免扫码 · 点击自动唤起支付宝直达付款")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                
                Spacer()
                
                Image(systemName: "arrow.up.right.circle.fill")
                    .font(.system(size: 22))
                    .foregroundColor(Color(red: 0.08, green: 0.49, blue: 0.98))
            }
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color(red: 0.08, green: 0.49, blue: 0.98).opacity(0.15), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.03), radius: 5, x: 0, y: 2)
        }
        .buttonStyle(.plain)
    }
    
    // MARK: - 微信支付卡片 (保存相册并打开微信)
    private var wechatJumpCard: some View {
        Button {
            showWechatGuideAlert = true
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(Color(red: 0.04, green: 0.73, blue: 0.35).gradient)
                        .frame(width: 50, height: 50)
                        .shadow(color: Color(red: 0.04, green: 0.73, blue: 0.35).opacity(0.28), radius: 6, x: 0, y: 3)
                    
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                        .font(.system(size: 22))
                        .foregroundColor(.white)
                }
                
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("微信支付")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.primary)
                        
                        Text("相册扫一扫")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(Color(red: 0.04, green: 0.73, blue: 0.35))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(red: 0.04, green: 0.73, blue: 0.35).opacity(0.12))
                            .clipShape(Capsule())
                    }
                    
                    Text("保存赞助码到相册并打开微信扫一扫")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                
                Spacer()
                
                Image(systemName: "arrow.up.right.circle.fill")
                    .font(.system(size: 22))
                    .foregroundColor(Color(red: 0.04, green: 0.73, blue: 0.35))
            }
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: .black.opacity(0.03), radius: 5, x: 0, y: 2)
        }
        .buttonStyle(.plain)
    }
    
    // MARK: - 备用二维码查看 (默认完全隐藏，备用入口)
    private var fallbackSection: some View {
        Menu {
            Button {
                qrSheetImageName = "SponsorAlipay"
                qrSheetTitle = "支付宝"
                showQRCodeSheet = true
            } label: {
                Label("查看支付宝赞助码", systemImage: "creditcard")
            }
            
            Button {
                qrSheetImageName = "SponsorWechat"
                qrSheetTitle = "微信支付"
                showQRCodeSheet = true
            } label: {
                Label("查看微信赞助码", systemImage: "bubble.left.and.bubble.right")
            }
        } label: {
            HStack(spacing: 4) {
                Text("若无法自动唤醒支付软件？点击此处")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
    }
    
    // MARK: - 底部说明
    private var footerNote: some View {
        VStack(spacing: 4) {
            Text("您的赞助将全部用于开发维护、证书分发及服务器资源开销。")
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Text("衷心感谢每一位支持者的厚爱！")
                .font(.system(size: 11))
                .foregroundColor(Color(UIColor.tertiaryLabel))
                .multilineTextAlignment(.center)
        }
    }
    
    // MARK: - 直接跳转逻辑
    
    /// 直接唤醒支付宝 App 支付
    private func openAlipayDirectly() {
        let encoded = alipayQRCodeURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? alipayQRCodeURL
        let scheme = "alipays://platformapi/startapp?saId=10000007&qrcode=\(encoded)"
        
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.impactOccurred()
        
        if let url = URL(string: scheme), UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        } else if let webURL = URL(string: alipayQRCodeURL) {
            UIApplication.shared.open(webURL, options: [:], completionHandler: nil)
        } else {
            showToastMessage("未检测到支付宝客户端")
        }
    }
    
    /// 执行微信保存与唤醒 (使用合规的 weixin://，彻底杜绝 dl/scan 造成的页面无法访问错误)
    private func proceedOpenWechat() {
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.impactOccurred()
        
        // 1. 如果此前还没保存过，保存一次到相册，避免多次点击产生重复图片
        if !hasSavedWechatQR {
            if let img = UIImage(named: "SponsorWechat") {
                UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                hasSavedWechatQR = true
            }
        }
        
        // 2. 使用合规公开的 weixin:// Scheme 纯净打开微信（腾讯官方已关闭第三方的 dl/scan 协议）
        let weixinScheme = "weixin://"
        if let url = URL(string: weixinScheme), UIApplication.shared.canOpenURL(url) {
            showToastMessage("已保存赞助码，正在打开微信...")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
        } else {
            showToastMessage("已保存赞助码至相册，请打开微信扫一扫")
        }
    }
    
    private func showToastMessage(_ text: String) {
        toastMessage = text
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            showToast = true
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            withAnimation(.easeInOut(duration: 0.25)) {
                showToast = false
            }
        }
    }
}
