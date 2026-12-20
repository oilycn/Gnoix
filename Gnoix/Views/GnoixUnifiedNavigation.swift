import SwiftUI

public extension View {
    /// iOS 26+ 启用原生柔和顶部滚动边缘渐进模糊（模糊下边界自然延伸到导航栏标题下方，无硬横线）。
    /// `scrollEdgeEffectStyle` 需要 iOS 26 SDK（Xcode 26 / Swift 6.2）；CI 使用 Xcode 16.4 + iOS 18.5 SDK，
    /// 这里按 SDK 能力编译，旧 SDK 下退化为无操作，避免 "has no member 'scrollEdgeEffectStyle'"。
    @ViewBuilder
    func gnoixSoftTopScrollEdge() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
        #else
        self
        #endif
    }
}
