import SwiftUI

extension View {
    /// Match the native windowed scroll edge and fill its full screen gap.
    /// Apply once at the page boundary so loading, results and empty states
    /// share the same treatment without affecting sheets or playback overlays.
    @ViewBuilder
    func appScrollEdge() -> some View {
        #if os(macOS)
        scrollEdgeEffectStyle(.soft, for: .top)
            .modifier(FullscreenScrollEdge())
        #else
        self
        #endif
    }
}
