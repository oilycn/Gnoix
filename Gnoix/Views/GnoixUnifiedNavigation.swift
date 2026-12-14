import SwiftUI

public extension View {
    /// iOS 26+ 启用原生柔和顶部滚动边缘渐进模糊（模糊下边界自然延伸到导航栏标题下方，无硬横线）。
    @ViewBuilder
    func gnoixSoftTopScrollEdge() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }
}
