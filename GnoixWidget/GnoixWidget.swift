import Foundation
import WidgetKit
import SwiftUI
import AppIntents
import UIKit

// MARK: - Colors & Shared Helpers

private enum GnoixWidgetColors {
    // 石墨灰 + 薄荷绿质感版（2026-12-18 定稿：微渐变/玻璃/柔光，不回暖色）
    static let graphite = Color(red: 0.169, green: 0.184, blue: 0.200) // #2B2F33
    static let mint = Color(red: 0.310, green: 0.890, blue: 0.659) // #4FE3A8
    static let mintDeep = Color(red: 0.106, green: 0.639, blue: 0.420)
    static let warnOrange = Color(red: 0.961, green: 0.514, blue: 0.122)
    static let danger = Color(red: 0.898, green: 0.263, blue: 0.235)
    static let darkBackground = Color(red: 0.086, green: 0.094, blue: 0.102)
    static let lightText = graphite
    static let lightSecondary = graphite.opacity(0.58)
    static let darkText = Color.white
    static let darkSecondary = Color.white.opacity(0.60)
    static let teal = Color(red: 0.110, green: 0.760, blue: 0.620)
    static let mintPale = Color(red: 0.905, green: 0.980, blue: 0.945)
    static let graphiteLight = Color(red: 0.290, green: 0.322, blue: 0.353)
    static let graphiteDeep = Color(red: 0.118, green: 0.133, blue: 0.149)
    static let darkRaised = Color(red: 0.145, green: 0.165, blue: 0.180)
}

private struct GnoixWidgetPalette {
    let isDark: Bool
    var text: Color { isDark ? GnoixWidgetColors.darkText : GnoixWidgetColors.lightText }
    var secondary: Color { isDark ? GnoixWidgetColors.darkSecondary : GnoixWidgetColors.lightSecondary }
    var muted: Color { isDark ? Color.white.opacity(0.46) : GnoixWidgetColors.graphite.opacity(0.48) }
    var background: Color { isDark ? GnoixWidgetColors.darkBackground : Color.white }
    var cardFill: Color { isDark ? Color.white.opacity(0.06) : Color(red: 0.953, green: 0.957, blue: 0.961) }
    var cardStroke: Color { isDark ? Color.white.opacity(0.10) : GnoixWidgetColors.graphite.opacity(0.08) }
    var track: Color { isDark ? Color.white.opacity(0.12) : Color(red: 0.839, green: 0.918, blue: 0.886) }
    var buttonFill: Color { cardFill }
    var buttonStroke: Color { cardStroke }
    var primaryFill: Color { isDark ? Color.white : GnoixWidgetColors.graphite }
    var primaryText: Color { isDark ? GnoixWidgetColors.graphite : Color.white }
    var accent: Color { GnoixWidgetColors.mint }
    var backgroundGradient: LinearGradient {
        LinearGradient(
            colors: isDark
                ? [GnoixWidgetColors.darkRaised, GnoixWidgetColors.darkBackground]
                : [Color.white, GnoixWidgetColors.mintPale.opacity(0.72)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    var primaryGradient: LinearGradient {
        LinearGradient(
            colors: isDark
                ? [Color.white, Color(red: 0.875, green: 0.910, blue: 0.895)]
                : [GnoixWidgetColors.graphiteLight, GnoixWidgetColors.graphiteDeep],
            startPoint: .top, endPoint: .bottom)
    }
    var glassGradient: LinearGradient {
        LinearGradient(
            colors: isDark
                ? [Color.white.opacity(0.11), Color.white.opacity(0.045)]
                : [Color.white.opacity(0.92), GnoixWidgetColors.mint.opacity(0.13)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    var mintGradient: LinearGradient {
        LinearGradient(colors: [GnoixWidgetColors.mint, GnoixWidgetColors.teal],
                       startPoint: .leading, endPoint: .trailing)
    }
    var highlightStroke: Color { isDark ? Color.white.opacity(0.16) : Color.white.opacity(0.85) }
}

private extension View {
    func gnoixCard(palette: GnoixWidgetPalette, radius: CGFloat = 15) -> some View {
        self
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(palette.glassGradient)
                    .shadow(color: Color.black.opacity(palette.isDark ? 0.28 : 0.07), radius: 7, x: 0, y: 3)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(colors: [palette.highlightStroke, palette.cardStroke],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.8)
            )
    }

    @ViewBuilder
    func gnoixWidgetBackground(isDark: Bool) -> some View {
        if #available(iOS 17.0, *) {
            self.containerBackground(for: .widget) {
                GnoixAuroraBackground(isDark: isDark)
            }
        } else {
            self.background(GnoixAuroraBackground(isDark: isDark))
        }
    }

    /// 锁屏/配件小组件必须声明 containerBackground（iOS 17+），
    /// 否则 WidgetKit 会判定未适配容器背景，导致锁屏添加后不显示/空白。
    @ViewBuilder
    func gnoixAccessoryContainerBackground() -> some View {
        if #available(iOS 17.0, *) {
            self.containerBackground(for: .widget) {
                Color.clear
            }
        } else {
            self
        }
    }
}

private struct GnoixAuroraBackground: View {
    let isDark: Bool
    private var palette: GnoixWidgetPalette { .init(isDark: isDark) }

    var body: some View {
        ZStack {
            palette.backgroundGradient
            // 右上极淡薄荷环境光，只给卡面一点呼吸感，不抢内容。
            RadialGradient(
                colors: [GnoixWidgetColors.mint.opacity(isDark ? 0.16 : 0.20), Color.clear],
                center: .topTrailing, startRadius: 0, endRadius: 190)
            RadialGradient(
                colors: [GnoixWidgetColors.teal.opacity(isDark ? 0.07 : 0.08), Color.clear],
                center: .bottomLeading, startRadius: 0, endRadius: 160)
        }
    }
}

private struct GnoixRingGauge: View {
    let progress: Double
    let lineWidth: CGFloat
    let trackColor: Color
    var color: Color = GnoixWidgetColors.mint
    var useMintGradient: Bool = true
    /// 续签中旋转高光段的旋转角（timeline 0.5 秒条目递增）；nil=无光效（空闲/终态）。
    /// 进度弧本身不旋转，弧长始终=真实进度，光只在环上跑。
    var glowRotationDegrees: Double? = nil

    private var clampedProgress: Double { max(0.03, min(1.0, progress)) }

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let radius = max(0, (side - lineWidth) / 2)
            let angle = Angle.degrees(clampedProgress * 360 - 90)
            ZStack {
                Circle()
                    .stroke(trackColor, lineWidth: lineWidth)
                Circle()
                    .trim(from: 0, to: clampedProgress)
                    .stroke(
                        useMintGradient
                            ? AnyShapeStyle(AngularGradient(
                                colors: [GnoixWidgetColors.mint, GnoixWidgetColors.teal, GnoixWidgetColors.mintDeep, GnoixWidgetColors.teal, GnoixWidgetColors.mint],
                                center: .center, startAngle: .degrees(-90), endAngle: .degrees(270)))
                            : AnyShapeStyle(color),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .shadow(color: color.opacity(0.38), radius: 4, x: 0, y: 1)
                // 续签中旋转光效：一段高光弧沿环跑 + 头部光点，弧长进度不动。
                if let glow = glowRotationDegrees {
                    Circle()
                        .trim(from: 0, to: 0.22)
                        .stroke(
                            AngularGradient(
                                colors: [Color.white.opacity(0.0), GnoixWidgetColors.mint.opacity(0.55), Color.white.opacity(0.95)],
                                center: .center, startAngle: .degrees(0), endAngle: .degrees(79.2)),
                            style: StrokeStyle(lineWidth: lineWidth + 2.2, lineCap: .round))
                        .rotationEffect(.degrees(-90 + glow))
                        .shadow(color: GnoixWidgetColors.mint.opacity(0.85), radius: 6, x: 0, y: 0)
                        .blur(radius: 0.6)
                    let headAngle = Angle.degrees(glow + 0.22 * 360 - 90)
                    Circle()
                        .fill(Color.white)
                        .frame(width: lineWidth + 3.5, height: lineWidth + 3.5)
                        .overlay(Circle().strokeBorder(GnoixWidgetColors.mint, lineWidth: 2))
                        .shadow(color: GnoixWidgetColors.mint.opacity(0.95), radius: 7, x: 0, y: 0)
                        .offset(x: radius * CGFloat(cos(headAngle.radians)),
                                y: radius * CGFloat(sin(headAngle.radians)))
                }
                // 弧端实心点（警示/过期时随环色，正常态用深薄荷避免发白），
                // 满圈/近零时隐藏，避免正上方小白圈。
                if clampedProgress > 0.04 && clampedProgress < 0.985 {
                Circle()
                    .fill(useMintGradient ? GnoixWidgetColors.mint : color)
                    .frame(width: lineWidth + 2.5, height: lineWidth + 2.5)
                    .overlay(Circle().strokeBorder(Color.white, lineWidth: 1.6))
                    .shadow(color: color.opacity(0.45), radius: 3, x: 0, y: 0)
                    .offset(x: radius * CGFloat(cos(angle.radians)),
                            y: radius * CGFloat(sin(angle.radians)))
                }
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct GnoixLinkButton: View {
    let title: String
    let systemImage: String
    let destination: URL
    let palette: GnoixWidgetPalette
    var primary: Bool = false
    var iconOnly: Bool = false
    var height: CGFloat = 36
    var fontSize: CGFloat = 13
    var iconSize: CGFloat = 14
    var cornerRadius: CGFloat = 13
    var trailingChevron: Bool = false
    var showsLeadingIcon: Bool = true
    /// 续签按钮专用：iOS 17+ 用 Button(intent:) 后台续签不回 App，
    /// iOS 16 保留 Link 深链回 App；沙盒/VPN 等其它按钮不启用、行为不变。
    var useRenewIntent: Bool = false
    /// 续签中禁用（防连点重复触发），视觉降透明度。
    var isDisabled: Bool = false

    var body: some View {
        Group {
            if useRenewIntent, #available(iOS 17.0, *) {
                Button(intent: GnoixWidgetRenewIntent()) { label }
                    .buttonStyle(.plain)
                    .disabled(isDisabled)
            } else {
                Link(destination: destination) { label }
            }
        }
        .opacity(isDisabled ? 0.62 : 1.0)
        .allowsHitTesting(!isDisabled)
    }

    private var label: some View {
        Group {
            if iconOnly {
                Image(systemName: systemImage)
                    .font(.system(size: iconSize, weight: .bold))
            } else if trailingChevron {
                ZStack {
                    HStack(spacing: 5) {
                        if showsLeadingIcon {
                            Image(systemName: systemImage)
                                .font(.system(size: iconSize, weight: .bold))
                        }
                        Text(title)
                            .font(.system(size: fontSize, weight: .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    HStack {
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: max(9, fontSize - 2), weight: .semibold))
                            .opacity(0.85)
                    }
                    .padding(.horizontal, 12)
                }
            } else {
                HStack(spacing: 5) {
                    Image(systemName: systemImage)
                        .font(.system(size: iconSize, weight: .bold))
                    Text(title)
                        .font(.system(size: fontSize, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
        }
        .foregroundColor(primary ? palette.primaryText : palette.text.opacity(0.9))
        .frame(maxWidth: iconOnly ? nil : .infinity, minHeight: height)
        .frame(width: iconOnly ? height : nil)
        .accessibilityLabel(title)
        .background(
            Group {
                if primary {
                    palette.primaryGradient
                } else {
                    palette.glassGradient
                }
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [palette.highlightStroke.opacity(primary ? 0.55 : 1),
                                 palette.buttonStroke],
                        startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(primary ? (palette.isDark ? 0.30 : 0.20) : 0.06),
                radius: primary ? 6 : 4, x: 0, y: 3)
    }
}

private struct GnoixStatusChip: View {
    let text: String
    let palette: GnoixWidgetPalette
    var warn: Bool = false
    var expired: Bool = false
    var fontSize: CGFloat = 11.5
    var dotSize: CGFloat = 7
    var spacing: CGFloat = 5

    private var dotColor: Color {
        if expired { return GnoixWidgetColors.danger }
        if warn { return GnoixWidgetColors.warnOrange }
        return GnoixWidgetColors.mint
    }

    var body: some View {
        HStack(spacing: spacing) {
            Circle()
                .fill(dotColor)
                .frame(width: dotSize, height: dotSize)
                .overlay(Circle().strokeBorder(Color.white.opacity(0.75), lineWidth: 1))
                .shadow(color: dotColor.opacity(0.55), radius: 3, x: 0, y: 0)
            Text(text)
                .font(.system(size: fontSize, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .foregroundColor(palette.text.opacity(0.9))
    }
}

// MARK: - Entry

struct GnoixWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: GnoixWidgetSnapshot
    let isPlaceholder: Bool

    var daysRemaining: Int {
        if let expiry = snapshot.certExpiryDate {
            let seconds = expiry.timeIntervalSince(date)
            if seconds <= 0 { return 0 }
            return Int(ceil(seconds / 86400.0))
        }
        return snapshot.certDaysRemaining
    }

    var effectiveCertIsValid: Bool {
        if let expiry = snapshot.certExpiryDate {
            return expiry > date
        }
        return snapshot.certIsValid
    }

    func effectiveDaysRemaining(for app: GnoixWidgetApp) -> Int {
        if let expiry = app.expirationDate {
            let seconds = expiry.timeIntervalSince(date)
            if seconds <= 0 { return 0 }
            return Int(ceil(seconds / 86400.0))
        }
        return app.daysRemaining
    }

    var ringProgress: Double {
        guard snapshot.hasData, effectiveCertIsValid else { return 0.04 }
        if let days = snapshot.certExpiryDate == nil ? Optional(snapshot.certDaysRemaining) : Optional(daysRemaining) {
            return max(0.08, min(1.0, Double(days) / 7.0))
        }
        return 0.08
    }

    var displayDaysText: String {
        guard snapshot.hasData, effectiveCertIsValid else { return "—" }
        return "\(daysRemaining)"
    }

    var statusText: String {
        if !snapshot.hasData { return "等待同步" }
        if !effectiveCertIsValid { return "证书已过期" }
        if daysRemaining <= 2 { return "即将到期" }
        return "正常"
    }

    var expiryText: String? {
        guard snapshot.hasData, let expiry = snapshot.certExpiryDate else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日到期"
        return f.string(from: expiry)
    }

    var shortExpiryText: String? {
        guard snapshot.hasData, let expiry = snapshot.certExpiryDate else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M/d到期"
        return f.string(from: expiry)
    }

    var ringColor: Color {
        if !snapshot.hasData { return Color.gray.opacity(0.55) }
        if !effectiveCertIsValid { return GnoixWidgetColors.danger }
        if daysRemaining <= 1 { return GnoixWidgetColors.warnOrange }
        return GnoixWidgetColors.mint
    }

    var isWarning: Bool {
        !snapshot.hasData || !effectiveCertIsValid || daysRemaining <= 2
    }

    var appleIDActiveCount: Int {
        snapshot.appleIDActiveCount ?? snapshot.sideloadedActiveCount
    }

    var p12ActiveCount: Int {
        snapshot.p12ActiveCount ?? 0
    }

    var desktopBreakdownText: String {
        "ID \(appleIDActiveCount)/\(max(1, snapshot.sideloadedLimit)) · P12 \(p12ActiveCount)"
    }

    var musicElapsed: Double {
        guard let music = snapshot.music, music.hasTrack else { return 0 }
        var elapsed = music.currentTime
        if music.isPlaying {
            elapsed += max(0, date.timeIntervalSince(snapshot.updatedAt))
        }
        if music.duration > 0 {
            elapsed = min(elapsed, music.duration)
        }
        return max(0, elapsed)
    }

    var musicProgress: Double {
        guard let music = snapshot.music, music.hasTrack, music.duration > 0 else { return 0 }
        return min(1, max(0, musicElapsed / music.duration))
    }

    /// 当前应显示的歌词行：有 upcomingLyrics 时按 entry.date 推算的播放位置选行
    /// （timeline 预生成条目逐行切换）；暂停冻结在快照行；无数据回退 lyricLine。
    var displayLyricLine: String? {
        guard let music = snapshot.music, music.hasTrack else { return nil }
        if let lines = music.upcomingLyrics, !lines.isEmpty {
            let pos = musicElapsed
            var current: String? = music.lyricLine
            for line in lines where line.time <= pos + 0.05 { current = line.text }
            return current
        }
        return music.lyricLine
    }

    /// 播放中实时进度区间：起点=快照时刻-已播时长，终点=起点+总时长。
    /// ProgressView/Text(timerInterval:) 由系统逐秒推进，不靠 timeline 条目；
    /// 暂停返回 nil 走静态条冻结；切歌/拖动后宿主 publish 新快照即重新校准。
    /// 已播完（entry.date 越过终点）的陈旧快照返回 nil，避免计时视图越界显示。
    var musicTimerInterval: ClosedRange<Date>? {
        guard let music = snapshot.music, music.hasTrack, music.isPlaying, music.duration > 0 else { return nil }
        let start = snapshot.updatedAt.addingTimeInterval(-max(0, music.currentTime))
        let end = start.addingTimeInterval(music.duration)
        guard end > start, date < end else { return nil }
        return start...end
    }

    /// 小组件续签反馈状态机（快照 renewState + renewUpdatedAt，按 entry.date 判定）：
    /// 空闲 nil（圆环=剩余天数）；running 最多展示 10 分钟（宿主被杀后不永久残留）；
    /// 成功停留 10 秒、失败停留 12 秒后自动回空闲，不再常驻「续签成功」。
    /// timeline 为终态预生成定点回落条目、为 running 预生成 1 秒粒度动态条目。
    var renewFeedbackState: GnoixWidgetRenewState? {
        guard let raw = snapshot.renewState,
              let state = GnoixWidgetRenewState(rawValue: raw),
              let at = snapshot.renewUpdatedAt else { return nil }
        let age = date.timeIntervalSince(at)
        guard age >= -60 else { return nil }
        return age <= state.terminalDisplaySeconds ? state : nil
    }

    /// 圆环实际弧长：空闲=剩余天数进度；续签中=真实进度（无分数时呼吸弧）；
    /// 成功满圈；失败满圈橙环。
    var displayRingProgress: Double {
        switch renewFeedbackState {
        case .running:
            if let progress = snapshot.renewProgress {
                return max(0.10, min(0.95, progress))
            }
            // 无进度分数（门禁检查期/旧快照）：弧长随时间呼吸 0.28...0.62。
            let phase = date.timeIntervalSince1970
            return 0.45 + 0.17 * sin(phase * 1.4)
        case .succeeded, .failed:
            return 1.0
        case nil:
            return ringProgress
        }
    }

    /// 续签中高光段旋转角：按绝对时间 72°/秒（5 秒一圈）递增，跨阶段 publish 不跳变；
    /// timeline 0.5 秒条目逐帧推进（每帧 36°，高光弧长 79° 前后重叠，观感连续）。
    /// 空闲/终态 nil 无光效；成功满圈绿勾、失败橙环均不带旋转光。
    var displayGlowRotation: Double? {
        guard renewFeedbackState == .running else { return nil }
        return (date.timeIntervalSince1970 * 72).truncatingRemainder(dividingBy: 360)
    }

    var displayRingColor: Color {
        switch renewFeedbackState {
        case .running, .succeeded: return GnoixWidgetColors.mint
        case .failed: return GnoixWidgetColors.warnOrange
        case nil: return ringColor
        }
    }

    var displayRingUseMintGradient: Bool {
        switch renewFeedbackState {
        case .running, .succeeded: return true
        case .failed: return false
        case nil: return snapshot.hasData && effectiveCertIsValid && daysRemaining > 1
        }
    }

    /// 环内阶段文案（宿主 publish 的真实阶段，旧快照兜底 renewMessage）。
    var renewStageText: String {
        if let stage = snapshot.renewStage, !stage.isEmpty { return stage }
        return "续签中…"
    }

    var renewPercentText: String? {
        guard renewFeedbackState == .running,
              let progress = snapshot.renewProgress, progress > 0 else { return nil }
        return "\(Int((min(0.95, progress) * 100).rounded()))%"
    }

    /// 环内失败原因简文（首行截断，完整原因以完成通知/打开 App 为准）。
    var renewFailureText: String {
        let raw = (snapshot.renewMessage ?? "请打开 Gnoix 查看详情")
            .components(separatedBy: "\n").first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        let text = raw.isEmpty ? "请打开 Gnoix 查看详情" : raw
        return text.count > 26 ? String(text.prefix(26)) + "…" : text
    }

    var renewButtonTitle: String {
        switch renewFeedbackState {
        case .running: return "续签中…"
        case .succeeded: return "续签成功"
        case .failed: return "续签失败·重试"
        case nil: return "一键续签"
        }
    }

    var renewButtonIcon: String {
        switch renewFeedbackState {
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .running, nil: return "arrow.triangle.2.circlepath"
        }
    }
}

private func formatTime(_ seconds: Double) -> String {
    let total = max(0, Int(seconds))
    return String(format: "%02d:%02d", total / 60, total % 60)
}

private func appColor(_ index: Int, isDark: Bool) -> Color {
    switch abs(index) % 3 {
    case 0: return GnoixWidgetColors.mint.opacity(isDark ? 0.85 : 0.75)
    case 1: return isDark ? Color.white.opacity(0.16) : GnoixWidgetColors.graphite
    default: return isDark ? Color.white.opacity(0.10) : GnoixWidgetColors.graphite.opacity(0.14)
    }
}

private func appGradient(_ index: Int, isDark: Bool) -> LinearGradient {
    switch abs(index) % 3 {
    case 0:
        return LinearGradient(colors: [GnoixWidgetColors.mint, GnoixWidgetColors.teal],
                              startPoint: .topLeading, endPoint: .bottomTrailing)
    case 1:
        return LinearGradient(
            colors: isDark
                ? [Color.white.opacity(0.22), Color.white.opacity(0.10)]
                : [GnoixWidgetColors.graphiteLight, GnoixWidgetColors.graphiteDeep],
            startPoint: .topLeading, endPoint: .bottomTrailing)
    default:
        return LinearGradient(
            colors: isDark
                ? [Color.white.opacity(0.14), Color.white.opacity(0.06)]
                : [Color(red: 0.918, green: 0.945, blue: 0.929), GnoixWidgetColors.mint.opacity(0.28)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// 圆环中心内容：空闲=大数字天数（现状）；续签中=阶段文案多行居中+百分比；
/// 成功=绿勾+「续签成功」+新剩余天数；失败=橙色警示+「续签失败」+原因简文。
/// 三尺寸共用，字号按环径自适应，文本框宽=环径-20 防贴环/溢出。
private struct GnoixRenewRingCenter: View {
    let entry: GnoixWidgetEntry
    let palette: GnoixWidgetPalette
    let diameter: CGFloat
    var daysFontSize: CGFloat = 38
    var dayUnitFontSize: CGFloat = 12.5

    var body: some View {
        switch entry.renewFeedbackState {
        case .running:
            VStack(spacing: 2) {
                Text(entry.renewStageText)
                    .font(.system(size: diameter >= 84 ? 11.5 : 10.5, weight: .heavy))
                    .foregroundColor(palette.text)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .minimumScaleFactor(0.68)
                if let percent = entry.renewPercentText {
                    Text(percent)
                        .font(.system(size: 11, weight: .heavy, design: .rounded))
                        .foregroundColor(GnoixWidgetColors.mintDeep)
                        .lineLimit(1)
                }
            }
            .frame(width: diameter - 20)
        case .succeeded:
            VStack(spacing: 1) {
                Image(systemName: "checkmark")
                    .font(.system(size: diameter >= 84 ? 20 : 17, weight: .heavy))
                    .foregroundColor(GnoixWidgetColors.mintDeep)
                Text("续签成功")
                    .font(.system(size: diameter >= 84 ? 12 : 11, weight: .heavy))
                    .foregroundColor(palette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text("剩余 \(entry.displayDaysText) 天")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(palette.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(width: diameter - 16)
        case .failed:
            VStack(spacing: 1) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: diameter >= 84 ? 16 : 14, weight: .heavy))
                    .foregroundColor(GnoixWidgetColors.warnOrange)
                Text("续签失败")
                    .font(.system(size: diameter >= 84 ? 12 : 11, weight: .heavy))
                    .foregroundColor(palette.text)
                    .lineLimit(1)
                Text(entry.renewFailureText)
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundColor(palette.muted)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
            }
            .frame(width: diameter - 18)
        case nil:
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(entry.displayDaysText)
                    .font(.system(size: daysFontSize, weight: .heavy, design: .rounded))
                    .foregroundColor(palette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text("天")
                    .font(.system(size: dayUnitFontSize, weight: .heavy))
                    .foregroundColor(palette.secondary)
            }
        }
    }
}

// MARK: - Small Status Widget
//
// 照参考图收准（2026-12-18）：顶部绿点「自签有效」左、「到期日 M月d日」小字右，
// 大圆环居中主导，环下「最近到期 应用名」，底部深灰胶囊「一键续签」+ 右箭头。
// 参考图卡面约 570×674（竖长），环径/卡宽 ≈56%；158 方卡内若环径取 55%（87），
// 与顶部行+最近到期+按钮+环上下 ≥8 间距合计超出 158 约 15pt，无法同时成立。
// 故取方卡内可行的最大主导环径 72（45.6% 卡宽），保住间距语言：
// pt 预算（small 158×158）：纵向 padding 7×2=14 + 顶部行 12 + 间距 8 + 圆环 72
//   + 间距 8 + 最近到期 11 + 间距 5 + 按钮 28 = 158。
// 横向 padding 9×2（与纵向 7 接近，2026-12-19 收左右留白），内容宽 140，按钮随之放宽。
// 顶部行宽估算：左 绿点6+间距4+「自签有效」12pt×4=58，右「到期日 12月24日」9.5pt≈71，
//   加 Spacer 最小 2 合计 ≈131，靠 minimumScaleFactor 微缩约 1% 防截断（不省略）。

private struct GnoixStatusSmallView: View {
    let entry: GnoixWidgetEntry
    @Environment(\.colorScheme) private var colorScheme
    private var isDark: Bool { colorScheme == .dark }
    private var palette: GnoixWidgetPalette { .init(isDark: isDark) }

    // 顶部右侧到期日（照图「到期日 12月24日」）；仅展示格式，不动续签逻辑。
    private var headerExpiryText: String? {
        guard entry.snapshot.hasData, entry.effectiveCertIsValid, let expiry = entry.snapshot.certExpiryDate else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "'到期日' M月d日"
        return f.string(from: expiry)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                GnoixStatusChip(
                    text: entry.snapshot.hasData ? (entry.effectiveCertIsValid ? "自签有效" : "证书已过期") : "等待同步",
                    palette: palette,
                    warn: entry.snapshot.hasData && entry.effectiveCertIsValid && entry.daysRemaining <= 1,
                    expired: entry.snapshot.hasData && !entry.effectiveCertIsValid,
                    fontSize: 12,
                    dotSize: 6,
                    spacing: 4
                )
                Spacer(minLength: 2)
                if let headerExpiryText = headerExpiryText {
                    Text(headerExpiryText)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(palette.muted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .frame(height: 12)

            Spacer().frame(height: 8)

            ZStack {
                GnoixRingGauge(progress: entry.displayRingProgress, lineWidth: 7.5, trackColor: palette.track, color: entry.displayRingColor, useMintGradient: entry.displayRingUseMintGradient, glowRotationDegrees: entry.displayGlowRotation)
                GnoixRenewRingCenter(entry: entry, palette: palette, diameter: 72, daysFontSize: 38, dayUnitFontSize: 12.5)
            }
            .frame(width: 72, height: 72)

            Spacer().frame(height: 8)

            Group {
                if entry.snapshot.hasData, let name = entry.snapshot.nextRenewAppName {
                    HStack(spacing: 4) {
                        Text("最近到期")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(palette.muted)
                        Text(name)
                            .font(.system(size: 11, weight: .heavy))
                            .foregroundColor(palette.text.opacity(0.88))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                } else {
                    Text(entry.snapshot.hasData
                         ? (entry.shortExpiryText ?? "暂无待续签")
                         : "打开 Gnoix 同步")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(palette.muted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .frame(height: 11)

            Spacer().frame(height: 5)

            GnoixLinkButton(
                title: entry.renewButtonTitle,
                systemImage: entry.renewButtonIcon,
                destination: GnoixWidgetLinks.renew,
                palette: palette,
                primary: true,
                height: 28,
                fontSize: 13,
                iconSize: 13,
                cornerRadius: 14,
                trailingChevron: true,
                showsLeadingIcon: false,
                useRenewIntent: true,
                isDisabled: entry.renewFeedbackState == .running
            )
            .frame(height: 28)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .widgetURL(GnoixWidgetLinks.open)
        .gnoixWidgetBackground(isDark: isDark)
    }
}

// MARK: - Medium Status Widget
//
// pt 预算（medium ≈329×155，2026-12-19 收左右留白：横边距 10 与纵边距 12 接近）：
// 纵向 padding 12×2=24，内容高 131；横向 padding 10×2，内容宽 309。
// 左栏宽 106：上下留白 8×2 + 圆环 92 + 环下间距 8 + 状态到期一行 13 = 129 ≤ 131
// 右栏宽 ≈183（左栏 106 + 分隔两侧 10×2）：指标 3 行 ×29 + 间距 14 + 快捷行 30 = 131
// 快捷为续签胶囊（带右箭头）+ 沙盒/VPN 圆图标；指标图标底色收淡。

private struct GnoixStatusMediumView: View {
    let entry: GnoixWidgetEntry
    @Environment(\.colorScheme) private var colorScheme
    private var isDark: Bool { colorScheme == .dark }
    private var palette: GnoixWidgetPalette { .init(isDark: isDark) }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                Spacer().frame(height: 8)

                ZStack {
                    GnoixRingGauge(progress: entry.displayRingProgress, lineWidth: 7.5, trackColor: palette.track, color: entry.displayRingColor, useMintGradient: entry.displayRingUseMintGradient, glowRotationDegrees: entry.displayGlowRotation)
                    GnoixRenewRingCenter(entry: entry, palette: palette, diameter: 92, daysFontSize: 38, dayUnitFontSize: 13)
                }
                .frame(width: 92, height: 92)

                Spacer().frame(height: 8)

                GnoixStatusChip(
                    text: entry.snapshot.hasData
                        ? (entry.effectiveCertIsValid ? (entry.expiryText ?? "自签有效") : "证书已过期")
                        : "等待同步",
                    palette: palette,
                    warn: entry.snapshot.hasData && entry.effectiveCertIsValid && entry.daysRemaining <= 1,
                    expired: entry.snapshot.hasData && !entry.effectiveCertIsValid,
                    fontSize: 11
                )
                .frame(height: 13)

                Spacer().frame(height: 8)
            }
            .frame(width: 106)
            .padding(.trailing, 10)
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(palette.cardStroke)
                    .frame(width: 0.8)
                    .padding(.vertical, 2)
            }

            VStack(spacing: 0) {
                metricRow(icon: "clock.arrow.circlepath", title: "待续签",
                          value: entry.snapshot.hasData ? "\(entry.snapshot.pendingRenewCount) 个" : "—")
                metricRow(icon: "square.grid.2x2", title: "自签 · 沙盒",
                          value: "\(entry.snapshot.sideloadedActiveCount) · \(entry.snapshot.containerCount)")
                metricRow(icon: "puzzlepiece.fill", title: "插件",
                          value: "\(entry.snapshot.enabledPluginCount) 已启用")

                Spacer().frame(height: 14)

                HStack(spacing: 8) {
                    GnoixLinkButton(title: entry.renewButtonTitle, systemImage: entry.renewButtonIcon, destination: GnoixWidgetLinks.renew, palette: palette, primary: true, height: 30, fontSize: 12.5, iconSize: 13, cornerRadius: 15, trailingChevron: true, showsLeadingIcon: false, useRenewIntent: true, isDisabled: entry.renewFeedbackState == .running)
                    GnoixLinkButton(title: "沙盒", systemImage: "square.grid.2x2", destination: GnoixWidgetLinks.sandbox, palette: palette, iconOnly: true, height: 30, iconSize: 13, cornerRadius: 15)
                    GnoixLinkButton(title: "VPN", systemImage: "lock.shield", destination: GnoixWidgetLinks.vpn, palette: palette, iconOnly: true, height: 30, iconSize: 13, cornerRadius: 15)
                }
                .frame(height: 30)
            }
            .padding(.leading, 10)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .widgetURL(GnoixWidgetLinks.open)
        .gnoixWidgetBackground(isDark: isDark)
    }

    private func metricRow(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(GnoixWidgetColors.mintDeep)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(LinearGradient(
                            colors: [GnoixWidgetColors.mint.opacity(isDark ? 0.26 : 0.30),
                                     GnoixWidgetColors.teal.opacity(isDark ? 0.12 : 0.14)],
                            startPoint: .topLeading, endPoint: .bottomTrailing))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.highlightStroke.opacity(0.8), lineWidth: 0.7)
                )
                .shadow(color: GnoixWidgetColors.mint.opacity(0.20), radius: 3, x: 0, y: 1)
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 6)
            Text(value)
                .font(.system(size: 14.5, weight: .heavy, design: .rounded))
                .foregroundColor(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(height: 29)
    }
}

// MARK: - Large Status Widget
//
// pt 预算（large ≈329×345，2026-12-19 收左右留白：横/纵边距同为 10）：
// padding 10×2，内容 309×325。
// 标题 18 + 间距 10 + 头部 80（圆环 80，右侧文字间距 18）+ 间距 10 + 应用列表 152
//   + 间距 8 + 按钮 40 = 318 ≤ 325，余量由 Spacer 吸收。

private struct GnoixStatusLargeView: View {
    let entry: GnoixWidgetEntry
    @Environment(\.colorScheme) private var colorScheme
    private var isDark: Bool { colorScheme == .dark }
    private var palette: GnoixWidgetPalette { .init(isDark: isDark) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Gnoix 自签工作台")
                    .font(.system(size: 15.5, weight: .heavy))
                    .foregroundColor(palette.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                GnoixStatusChip(
                    text: entry.snapshot.hasData ? (entry.effectiveCertIsValid ? "自签有效" : "证书已过期") : "等待同步",
                    palette: palette,
                    warn: entry.snapshot.hasData && entry.effectiveCertIsValid && entry.daysRemaining <= 1,
                    expired: entry.snapshot.hasData && !entry.effectiveCertIsValid,
                    fontSize: 11
                )
            }
            .frame(height: 18)

            Spacer(minLength: 10)

            HStack(spacing: 18) {
                ZStack {
                    GnoixRingGauge(progress: entry.displayRingProgress, lineWidth: 7.5, trackColor: palette.track, color: entry.displayRingColor, useMintGradient: entry.displayRingUseMintGradient, glowRotationDegrees: entry.displayGlowRotation)
                    GnoixRenewRingCenter(entry: entry, palette: palette, diameter: 80, daysFontSize: 36, dayUnitFontSize: 12)
                }
                .frame(width: 80, height: 80)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("后台静默续签")
                            .font(.system(size: 14, weight: .heavy))
                            .foregroundColor(palette.text)
                            .lineLimit(1)
                        Text(entry.snapshot.autoRenewEnabled ? "已开启" : "未开启")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(entry.snapshot.autoRenewEnabled ? GnoixWidgetColors.mintDeep : palette.muted)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(LinearGradient(
                                    colors: entry.snapshot.autoRenewEnabled
                                        ? [GnoixWidgetColors.mint.opacity(isDark ? 0.28 : 0.34),
                                           GnoixWidgetColors.teal.opacity(isDark ? 0.16 : 0.20)]
                                        : [palette.cardFill, palette.cardFill],
                                    startPoint: .leading, endPoint: .trailing))
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    GnoixWidgetColors.mint.opacity(entry.snapshot.autoRenewEnabled ? 0.35 : 0),
                                    lineWidth: 0.7)
                            )
                    }
                    Text(entry.snapshot.hasData ? entry.snapshot.autoRenewSubtitle : "打开 Gnoix 同步数据")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(palette.muted)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                    Text("自签 \(entry.snapshot.sideloadedActiveCount) · 沙盒 \(entry.snapshot.containerCount) · 插件 \(entry.snapshot.enabledPluginCount)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(palette.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                Spacer(minLength: 0)
            }
            .frame(height: 80)

            Spacer(minLength: 10)

            VStack(spacing: 0) {
                if entry.snapshot.apps.isEmpty {
                    Text(entry.snapshot.hasData ? "暂无桌面自签应用" : "打开 Gnoix 同步数据")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(palette.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ForEach(Array(entry.snapshot.apps.prefix(3).enumerated()), id: \.element.id) { index, app in
                        appRow(app)
                        if index < min(3, entry.snapshot.apps.count) - 1 {
                            Divider().overlay(palette.cardStroke).padding(.leading, 44)
                        }
                    }
                }
            }
            .frame(height: 152)

            Spacer(minLength: 8)

            Group {
                if #available(iOS 17.0, *) {
                    Button(intent: GnoixWidgetRenewIntent()) { largeRenewLabel }
                        .buttonStyle(.plain)
                        .disabled(entry.renewFeedbackState == .running)
                } else {
                    Link(destination: GnoixWidgetLinks.renew) { largeRenewLabel }
                }
            }
            .opacity(entry.renewFeedbackState == .running ? 0.62 : 1.0)
            .allowsHitTesting(entry.renewFeedbackState != .running)
            .frame(height: 40)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .widgetURL(GnoixWidgetLinks.open)
        .gnoixWidgetBackground(isDark: isDark)
    }

    private var largeRenewLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: entry.renewButtonIcon)
                .font(.system(size: 13, weight: .bold))
            Text(entry.renewFeedbackState == nil ? "一键续签全部" : entry.renewButtonTitle)
                .font(.system(size: 13.5, weight: .bold))
                .lineLimit(1)
            Spacer(minLength: 4)
            if let state = entry.renewFeedbackState, state != .running,
               let message = entry.snapshot.renewMessage, !message.isEmpty {
                Text(message)
                    .font(.system(size: 11, weight: .semibold))
                    .opacity(0.75)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            } else if entry.snapshot.pendingRenewCount > 0 {
                Text("\(entry.snapshot.pendingRenewCount) 个待处理")
                    .font(.system(size: 11, weight: .semibold))
                    .opacity(0.75)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .opacity(0.85)
        }
        .foregroundColor(palette.primaryText)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(palette.primaryGradient))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    LinearGradient(colors: [palette.highlightStroke.opacity(0.55), palette.cardStroke],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(isDark ? 0.30 : 0.20), radius: 7, x: 0, y: 3)
    }

    private func appRow(_ app: GnoixWidgetApp) -> some View {
        let appDays = entry.effectiveDaysRemaining(for: app)
        let urgent = appDays <= 1
        let barGradient = urgent
            ? LinearGradient(colors: [GnoixWidgetColors.warnOrange, Color(red: 0.898, green: 0.360, blue: 0.118)],
                             startPoint: .leading, endPoint: .trailing)
            : palette.mintGradient
        return HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(appGradient(app.colorIndex, isDark: isDark))
                .frame(width: 34, height: 34)
                .overlay(
                    Text(String(app.name.prefix(1)))
                        .font(.system(size: 13, weight: .heavy))
                        .foregroundColor(abs(app.colorIndex) % 3 == 2 && !isDark ? palette.text : .white)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(palette.highlightStroke.opacity(0.7), lineWidth: 0.7)
                )
                .shadow(color: Color.black.opacity(isDark ? 0.25 : 0.12), radius: 4, x: 0, y: 2)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(app.name)
                        .font(.system(size: 13.5, weight: .heavy))
                        .foregroundColor(palette.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    if urgent {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(GnoixWidgetColors.warnOrange)
                    }
                    Text("\(max(0, appDays)) 天")
                        .font(.system(size: 13.5, weight: .heavy, design: .rounded))
                        .foregroundColor(urgent ? GnoixWidgetColors.warnOrange : palette.text)
                }
                HStack(spacing: 8) {
                    Text(appExpiryText(app))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(palette.muted)
                        .lineLimit(1)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(palette.track)
                            Capsule()
                                .fill(barGradient)
                                .shadow(color: (urgent ? GnoixWidgetColors.warnOrange : GnoixWidgetColors.mint).opacity(0.35),
                                        radius: 2.5, x: 0, y: 0)
                                .frame(width: max(4, geo.size.width * min(1, max(0.06, Double(appDays) / 7.0))))
                        }
                    }
                    .frame(height: 4)
                }
            }
        }
        .frame(height: 50)
    }

    private func appExpiryText(_ app: GnoixWidgetApp) -> String {
        guard let expiry = app.expirationDate else { return "剩余有效期" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日到期"
        return f.string(from: expiry)
    }
}

// MARK: - Music Widgets

private struct GnoixAlbumArtView: View {
    let size: CGFloat
    let seed: Int
    var artworkFileName: String? = nil

    private var artworkImage: UIImage? {
        guard artworkFileName != nil,
              let data = GnoixWidgetShared.loadArtworkData() else { return nil }
        return UIImage(data: data)
    }

    var body: some View {
        ZStack {
            if let artworkImage {
                Image(uiImage: artworkImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipped()
            }
            if artworkImage == nil {
            LinearGradient(
                colors: [GnoixWidgetColors.graphiteLight, GnoixWidgetColors.graphiteDeep],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(
                colors: [GnoixWidgetColors.mint.opacity(0.34), Color.clear],
                center: .topTrailing, startRadius: 0, endRadius: size * 0.85)
            Circle()
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                .frame(width: size * 0.80, height: size * 0.80)
            Circle()
                .strokeBorder(GnoixWidgetColors.mint.opacity(0.35), lineWidth: 1)
                .frame(width: size * 0.62, height: size * 0.62)
            Image(systemName: "music.note")
                .font(.system(size: size * 0.30, weight: .semibold))
                .foregroundStyle(LinearGradient(
                    colors: [GnoixWidgetColors.mint, GnoixWidgetColors.teal],
                    startPoint: .top, endPoint: .bottom))
                .shadow(color: GnoixWidgetColors.mint.opacity(0.45), radius: 4, x: 0, y: 1)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                .strokeBorder(
                    LinearGradient(colors: [Color.white.opacity(0.28), Color.white.opacity(0.06)],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(0.24), radius: 7, x: 0, y: 3)
    }
}

private struct GnoixMusicControlButton: View {
    let action: GnoixWidgetMusicCommandAction
    let systemImage: String
    let primary: Bool
    let diameter: CGFloat
    var palette: GnoixWidgetPalette = .init(isDark: false)

    var body: some View {
        Group {
            if #available(iOS 17.0, *) {
                interactiveButton
            } else {
                Link(destination: action.legacyURL) { label }
            }
        }
    }

    @available(iOS 17.0, *)
    @ViewBuilder
    private var interactiveButton: some View {
        switch action {
        case .previous:
            Button(intent: GnoixWidgetMusicPreviousIntent()) { label }
                .buttonStyle(.plain)
        case .toggle:
            Button(intent: GnoixWidgetMusicToggleIntent()) { label }
                .buttonStyle(.plain)
        case .next:
            Button(intent: GnoixWidgetMusicNextIntent()) { label }
                .buttonStyle(.plain)
        }
    }

    private var label: some View {
        Image(systemName: systemImage)
            .font(.system(size: primary ? diameter * 0.38 : diameter * 0.40, weight: .bold))
            .foregroundColor(primary ? palette.primaryText : palette.text)
            .frame(width: diameter, height: diameter)
            .background(primary ? AnyShapeStyle(palette.primaryGradient) : AnyShapeStyle(palette.glassGradient))
            .clipShape(Circle())
            .overlay(
                Circle().strokeBorder(
                    LinearGradient(colors: [palette.highlightStroke.opacity(primary ? 0.55 : 1),
                                            palette.cardStroke],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.8)
            )
            .shadow(color: Color.black.opacity(primary ? (palette.isDark ? 0.30 : 0.20) : 0.07),
                    radius: primary ? 6 : 4, x: 0, y: 3)
    }
}

// MARK: - Music Small / Medium
//
// pt 预算（2026-12-19 收左右留白：横/纵边距同为 10）：
// 小号 ≈158×158：padding 横10/纵10，内容 138×138。
//   顶部行（封面 58 + 歌名/歌手/状态）58 + 间距 10 + 进度行 20
//   + 间距 8 + 控制行 36 = 132 ≤ 138，余量由 Spacer 吸收。
// 中号 ≈329×155：padding 横10/纵10，内容 309×135，封面 96，封面与右栏间距 12。
//   右栏：歌名 24 + 间距 3 + 歌手 15 + 间距 7 + 歌词 20 + 间距 4
//   + 进度 20 + 间距 4 + 控制 36 = 133 ≤ 135（无歌词时 Spacer 补位）。

private struct GnoixMusicProgressRow: View {
    let entry: GnoixWidgetEntry
    let duration: Double
    let palette: GnoixWidgetPalette

    var body: some View {
        // 全宽条一行 + 下方左已播/右总时长一行（单份时间）。
        // 根因（真机 2026-12-19）：ProgressView(timerInterval:) 系统 .linear
        // 样式自带大号 currentValueLabel（已播时间），旧布局把它放进
        // HStack 与左右时间并排，label 挤压条宽（只剩约 1/3）且与左侧
        // 小字时间重复。必须用 label/currentValueLabel 空视图关掉自带
        // label，条才能 maxWidth 全宽；已播时间改由下方
        // Text(timerInterval:) 单独实时走。
        VStack(spacing: 2) {
            // 必须用系统 .linear 样式：WidgetKit 只对系统样式逐秒刷新
            // timerInterval 进度，自定义 ProgressViewStyle 只渲染静态快照。
            // 暂停态也用同一系统样式（value 静态值），避免切换时跳变。
            if let interval = entry.musicTimerInterval {
                ProgressView(timerInterval: interval, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .progressViewStyle(.linear)
                .tint(GnoixWidgetColors.teal)
                .frame(maxWidth: .infinity)
                .frame(height: 6)
            } else {
                ProgressView(value: entry.musicProgress)
                    .progressViewStyle(.linear)
                    .tint(GnoixWidgetColors.teal)
                    .frame(maxWidth: .infinity)
                    .frame(height: 6)
            }
            HStack(spacing: 6) {
                // 播放中已播时间由系统计时逐秒走；暂停静态冻结。
                if let interval = entry.musicTimerInterval {
                    Text(timerInterval: interval, countsDown: false)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.muted)
                } else {
                    Text(formatTime(entry.musicElapsed))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.muted)
                }
                Spacer(minLength: 0)
                Text(formatTime(duration))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(palette.muted)
            }
            .frame(height: 12)
        }
        .frame(height: 20)
    }
}

private struct GnoixMusicSmallView: View {
    let entry: GnoixWidgetEntry
    @Environment(\.colorScheme) private var colorScheme

    private var isDark: Bool { colorScheme == .dark }
    private var palette: GnoixWidgetPalette { .init(isDark: isDark) }

    var body: some View {
        if let music = entry.snapshot.music, music.hasTrack {
            GeometryReader { geo in
                // 小号预算≈158×158：放大封面到 72pt（旧 58pt），其余行距收紧仍完整显示
                let artSide = max(54, min(geo.size.width * 0.46, geo.size.height - 86))
                VStack(spacing: 0) {
                    HStack(alignment: .center, spacing: 8) {
                        GnoixAlbumArtView(
                            size: artSide,
                            seed: music.artworkSeed,
                            artworkFileName: music.artworkFileName
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(music.title)
                                .font(.system(size: 15, weight: .heavy))
                                .foregroundColor(palette.text)
                                .lineLimit(1)
                                .minimumScaleFactor(0.65)
                            Text(music.artist)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(palette.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(music.isPlaying ? GnoixWidgetColors.mint : palette.muted)
                                    .frame(width: 5, height: 5)
                                Text(music.isPlaying ? "正在播放" : "已暂停")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundColor(palette.muted)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: artSide)

                    Spacer(minLength: 6)

                    GnoixMusicProgressRow(entry: entry, duration: music.duration, palette: palette)

                    Spacer(minLength: 4)

                    HStack(spacing: 17) {
                        GnoixMusicControlButton(action: .previous, systemImage: "backward.end.fill", primary: false, diameter: 27, palette: palette)
                        GnoixMusicControlButton(action: .toggle, systemImage: music.isPlaying ? "pause.fill" : "play.fill", primary: true, diameter: 34, palette: palette)
                        GnoixMusicControlButton(action: .next, systemImage: "forward.end.fill", primary: false, diameter: 27, palette: palette)
                    }
                    .frame(height: 36)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .widgetURL(GnoixWidgetLinks.musicOpen)
            .gnoixWidgetBackground(isDark: isDark)
        } else {
            VStack(spacing: 7) {
                Image(systemName: "music.note")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundColor(palette.text.opacity(0.56))
                Text("暂无播放")
                    .font(.system(size: 15, weight: .heavy))
                    .foregroundColor(palette.text.opacity(0.86))
                Text("打开 Gnoix 音乐")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundColor(palette.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .widgetURL(GnoixWidgetLinks.musicOpen)
            .gnoixWidgetBackground(isDark: isDark)
        }
    }
}

private struct GnoixMusicMediumView: View {
    let entry: GnoixWidgetEntry
    @Environment(\.colorScheme) private var colorScheme

    private var isDark: Bool { colorScheme == .dark }
    private var palette: GnoixWidgetPalette { .init(isDark: isDark) }

    var body: some View {
        if let music = entry.snapshot.music, music.hasTrack {
            GeometryReader { geo in
                // 中号预算≈329×155：封面放大到约 122pt（旧 96pt），右栏仍保持 133pt 内完整显示
                let artSide = max(96, min(geo.size.width * 0.39, geo.size.height - 18))
                HStack(spacing: 12) {
                    GnoixAlbumArtView(
                        size: artSide,
                        seed: music.artworkSeed,
                        artworkFileName: music.artworkFileName
                    )
                    VStack(alignment: .leading, spacing: 0) {
                        Text(music.title)
                            .font(.system(size: 20, weight: .heavy))
                            .foregroundColor(palette.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                            .frame(height: 24)

                        HStack(spacing: 4) {
                            Circle()
                                .fill(music.isPlaying ? GnoixWidgetColors.mint : palette.muted)
                                .frame(width: 5, height: 5)
                            Text(music.artist)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(palette.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .padding(.top, 3)
                        .frame(height: 18, alignment: .leading)

                        if let lyric = (entry.displayLyricLine ?? music.lyricLine), !lyric.isEmpty {
                            Text("“\(lyric)”")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(palette.text.opacity(0.82))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frame(height: 20)
                                .gnoixCard(palette: palette, radius: 10)
                                .padding(.top, 7)
                        } else {
                            Spacer(minLength: 0).frame(height: 27)
                        }

                        Spacer(minLength: 0)

                        GnoixMusicProgressRow(entry: entry, duration: music.duration, palette: palette)
                            .padding(.top, 4)

                        HStack(spacing: 8) {
                            GnoixMusicControlButton(action: .previous, systemImage: "backward.end.fill", primary: false, diameter: 30, palette: palette)
                            GnoixMusicControlButton(action: .toggle, systemImage: music.isPlaying ? "pause.fill" : "play.fill", primary: true, diameter: 36, palette: palette)
                            GnoixMusicControlButton(action: .next, systemImage: "forward.end.fill", primary: false, diameter: 30, palette: palette)
                            Spacer(minLength: 4)
                            Text(music.qualityLabel.isEmpty ? "320K" : music.qualityLabel)
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundColor(palette.isDark ? GnoixWidgetColors.mint : GnoixWidgetColors.mintDeep)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(GnoixWidgetColors.mint.opacity(0.13)))
                                .overlay(Capsule().strokeBorder(GnoixWidgetColors.mint.opacity(0.22), lineWidth: 0.8))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .padding(.top, 4)
                        .frame(height: 40)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .widgetURL(GnoixWidgetLinks.musicOpen)
            .gnoixWidgetBackground(isDark: isDark)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(palette.text.opacity(0.56))
                Text("暂无正在播放的音乐")
                    .font(.system(size: 16, weight: .heavy))
                    .foregroundColor(palette.text.opacity(0.86))
                Text("打开 Gnoix 音乐开始播放")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(palette.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .widgetURL(GnoixWidgetLinks.musicOpen)
            .gnoixWidgetBackground(isDark: isDark)
        }
    }
}

// MARK: - Lock Screen Accessory Views

private struct GnoixAccessoryCircularView: View {
    let entry: GnoixWidgetEntry

    var body: some View {
        ZStack {
            AccessoryWidgetBackground()
            GnoixRingGauge(progress: entry.displayRingProgress, lineWidth: 4.5, trackColor: Color.white.opacity(0.18), color: entry.displayRingColor, useMintGradient: entry.displayRingUseMintGradient, glowRotationDegrees: entry.displayGlowRotation)
                .padding(4)
            switch entry.renewFeedbackState {
            case .running:
                VStack(spacing: 0) {
                    Text(entry.renewPercentText ?? "续签中")
                        .font(.system(size: 15, weight: .heavy, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text("续签中")
                        .font(.system(size: 9, weight: .heavy))
                        .opacity(0.75)
                }
            case .succeeded:
                VStack(spacing: 0) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 18, weight: .heavy))
                    Text("\(entry.displayDaysText) 天")
                        .font(.system(size: 9, weight: .heavy))
                        .opacity(0.75)
                }
            case .failed:
                VStack(spacing: 0) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 16, weight: .heavy))
                    Text("失败")
                        .font(.system(size: 9, weight: .heavy))
                        .opacity(0.75)
                }
            case nil:
                VStack(spacing: 0) {
                    Text(entry.displayDaysText)
                        .font(.system(size: 22, weight: .heavy, design: .rounded))
                    Text("天")
                        .font(.system(size: 10, weight: .heavy))
                        .opacity(0.75)
                }
            }
        }
        .widgetURL(GnoixWidgetLinks.open)
        .gnoixAccessoryContainerBackground()
    }
}

private struct GnoixAccessoryRectangularView: View {
    let entry: GnoixWidgetEntry

    var body: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(alignment: .leading, spacing: 1) {
                Text("Gnoix 自签")
                    .font(.system(size: 13, weight: .heavy))
                if entry.snapshot.hasData {
                    Text(entry.effectiveCertIsValid ? "证书有效 · \(entry.daysRemaining) 天后到期" : "证书已过期")
                        .font(.system(size: 11, weight: .bold))
                        .lineLimit(1)
                        .opacity(0.82)
                    if entry.snapshot.pendingRenewCount > 0 {
                        Text("\(entry.snapshot.pendingRenewCount) 项待续签")
                            .font(.system(size: 11, weight: .bold))
                            .opacity(0.72)
                    }
                } else {
                    Text("打开 Gnoix 同步状态")
                        .font(.system(size: 9, weight: .medium))
                        .opacity(0.7)
                }
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .widgetURL(GnoixWidgetLinks.open)
        .gnoixAccessoryContainerBackground()
    }
}

private struct GnoixAccessoryInlineView: View {
    let entry: GnoixWidgetEntry

    var body: some View {
        Group {
            if entry.snapshot.hasData {
                Label(
                    entry.effectiveCertIsValid ? "自签有效 · \(entry.daysRemaining) 天" : "自签已过期",
                    systemImage: entry.effectiveCertIsValid ? "checkmark.shield.fill" : "exclamationmark.triangle.fill"
                )
                .widgetURL(GnoixWidgetLinks.open)
            } else {
                Label("打开 Gnoix 同步", systemImage: "shield")
                    .widgetURL(GnoixWidgetLinks.open)
            }
        }
        .gnoixAccessoryContainerBackground()
    }
}

// MARK: - Widget Entry View & Bundle

private struct GnoixWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: GnoixWidgetEntry

    var body: some View {
        switch family {
        case .systemSmall:
            GnoixStatusSmallView(entry: entry)
        case .systemMedium:
            GnoixStatusMediumView(entry: entry)
        case .systemLarge:
            GnoixStatusLargeView(entry: entry)
        case .accessoryCircular:
            GnoixAccessoryCircularView(entry: entry)
        case .accessoryRectangular:
            GnoixAccessoryRectangularView(entry: entry)
        case .accessoryInline:
            GnoixAccessoryInlineView(entry: entry)
        default:
            GnoixStatusSmallView(entry: entry)
        }
    }
}

private struct GnoixMusicEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: GnoixWidgetEntry

    var body: some View {
        switch family {
        case .systemSmall:
            GnoixMusicSmallView(entry: entry)
        case .systemMedium:
            GnoixMusicMediumView(entry: entry)
        default:
            GnoixMusicSmallView(entry: entry)
        }
    }
}

private struct GnoixStatusWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> GnoixWidgetEntry {
        GnoixWidgetEntry(date: Date(), snapshot: .preview, isPlaceholder: true)
    }

    func getSnapshot(in context: Context, completion: @escaping (GnoixWidgetEntry) -> Void) {
        let snapshot = GnoixWidgetShared.loadSnapshot() ?? (context.isPreview ? .preview : .empty)
        completion(GnoixWidgetEntry(date: Date(), snapshot: snapshot, isPlaceholder: context.isPreview))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<GnoixWidgetEntry>) -> Void) {
        let snapshot = GnoixWidgetShared.loadSnapshot() ?? .empty
        let now = Date()
        var entries = [GnoixWidgetEntry(date: now, snapshot: snapshot, isPlaceholder: false)]

        // 续签状态机时间线（回落后 policy 触发重建恢复原策略）：
        // running 预生成 0.5 秒粒度条目驱动高光旋转/呼吸，45 秒后 reload 续命；
        // 成功/失败预生成定点回落条目，到时自动回到空闲天数显示。
        let renewEntry = entries[0]
        if let state = renewEntry.renewFeedbackState, let at = snapshot.renewUpdatedAt {
            switch state {
            case .running:
                for step in 1...90 {
                    entries.append(GnoixWidgetEntry(date: now.addingTimeInterval(TimeInterval(step) * 0.5), snapshot: snapshot, isPlaceholder: false))
                }
                completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(46))))
                return
            case .succeeded, .failed:
                let fallback = at.addingTimeInterval(state.terminalDisplaySeconds + 0.5)
                if fallback > now {
                    entries.append(GnoixWidgetEntry(date: fallback, snapshot: snapshot, isPlaceholder: false))
                    completion(Timeline(entries: entries, policy: .after(fallback.addingTimeInterval(1))))
                    return
                }
            }
        }

        let calendar = Calendar.current
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) {
            entries.append(GnoixWidgetEntry(date: tomorrow, snapshot: snapshot, isPlaceholder: false))
        }
        let nextRefresh = Date().addingTimeInterval(15 * 60)
        completion(Timeline(entries: entries, policy: .after(nextRefresh)))
    }
}

private struct GnoixMusicWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> GnoixWidgetEntry {
        GnoixWidgetEntry(date: Date(), snapshot: .preview, isPlaceholder: true)
    }

    func getSnapshot(in context: Context, completion: @escaping (GnoixWidgetEntry) -> Void) {
        let snapshot = GnoixWidgetShared.loadSnapshot() ?? (context.isPreview ? .preview : .empty)
        completion(GnoixWidgetEntry(date: Date(), snapshot: snapshot, isPlaceholder: context.isPreview))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<GnoixWidgetEntry>) -> Void) {
        let snapshot = GnoixWidgetShared.loadSnapshot() ?? .empty
        let now = Date()
        var entries = [GnoixWidgetEntry(date: now, snapshot: snapshot, isPlaceholder: false)]

        if let music = snapshot.music, music.hasTrack, music.isPlaying, music.duration > 0 {
            if let lines = music.upcomingLyrics, !lines.isEmpty {
                let anchor = snapshot.updatedAt.addingTimeInterval(-max(0, music.currentTime))
                var added = 0
                for line in lines {
                    let fire = anchor.addingTimeInterval(line.time)
                    if fire > now.addingTimeInterval(0.3), fire < now.addingTimeInterval(12 * 60), added < 80 {
                        entries.append(GnoixWidgetEntry(date: fire, snapshot: snapshot, isPlaceholder: false))
                        added += 1
                    }
                }
                if added > 0 {
                    let last = entries.last?.date ?? now
                    completion(Timeline(entries: entries, policy: .after(last.addingTimeInterval(5))))
                    return
                }
            }
            let remaining = max(0, music.duration - music.currentTime)
            let refreshInterval = min(max(15, remaining + 2), 15 * 60)
            completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(refreshInterval))))
            return
        }

        let nextRefresh = Date().addingTimeInterval(15 * 60)
        completion(Timeline(entries: entries, policy: .after(nextRefresh)))
    }
}

struct GnoixStatusWidget: Widget {
    let kind = GnoixWidgetKinds.status

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: GnoixStatusWidgetProvider()) { entry in
            GnoixWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Gnoix 自签")
        .description("查看自签有效期、沙盒与插件状态，快速续签。")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline
        ])
    }
}

struct GnoixMusicWidget: Widget {
    let kind = GnoixWidgetKinds.music

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: GnoixMusicWidgetProvider()) { entry in
            GnoixMusicEntryView(entry: entry)
        }
        .configurationDisplayName("Gnoix 音乐")
        .description("查看正在播放的歌曲、歌词与进度，并控制播放。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct GnoixWidgetBundle: WidgetBundle {
    var body: some Widget {
        GnoixStatusWidget()
        GnoixMusicWidget()
    }
}
