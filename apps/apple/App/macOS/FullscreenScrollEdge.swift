import AppKit
import SwiftUI

/// The native full screen toolbar lives in another window, so SwiftUI's scroll
/// edge effect cannot draw behind it. Keep the windowed effect and supply the
/// missing material only while this scroll view's own window is full screen.
struct FullscreenScrollEdge: ViewModifier {
    @State private var isFullscreen = false
    @State private var toolbarInset: CGFloat = 0
    @State private var scrollOpacity: CGFloat = 0

    private let fadeDistance: CGFloat = 24

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.safeAreaInsets.top
            } action: { inset in
                toolbarInset = max(0, inset)
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                let offset = geometry.contentOffset.y + geometry.contentInsets.top
                return min(1, max(0, offset / fadeDistance))
            } action: { _, opacity in
                // Once the edge is covered, scrolling no longer changes state.
                scrollOpacity = opacity
            }
            .background {
                FullscreenScrollEdgeWindow(isFullscreen: $isFullscreen)
                    .frame(width: 0, height: 0)
            }
            .overlay(alignment: .top) {
                if isFullscreen, toolbarInset > 0 {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .frame(height: toolbarInset + fadeDistance)
                        .mask {
                            LinearGradient(
                                colors: [.black, .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        }
                        .opacity(scrollOpacity)
                        // The overlay is proposed the scroll view's safe area;
                        // only its visual material extends behind the toolbar.
                        .ignoresSafeArea(edges: .top)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

private struct FullscreenScrollEdgeWindow: NSViewRepresentable {
    @Binding var isFullscreen: Bool

    func makeNSView(context: Context) -> WindowView {
        WindowView(isFullscreen: $isFullscreen)
    }

    func updateNSView(_ view: WindowView, context: Context) {
        view.isFullscreen = $isFullscreen
    }

    static func dismantleNSView(_ view: WindowView, coordinator: ()) {
        view.stopObserving()
    }

    final class WindowView: NSView {
        var isFullscreen: Binding<Bool>
        private weak var observedWindow: NSWindow?

        init(isFullscreen: Binding<Bool>) {
            self.isFullscreen = isFullscreen
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            observedWindow = window
            guard let window else { return }
            for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(updateFullscreen), name: name, object: window)
            }
            // Attaching the representable can happen during a SwiftUI update.
            DispatchQueue.main.async { [weak self] in self?.updateFullscreen() }
        }

        @objc private func updateFullscreen() {
            let value = observedWindow?.styleMask.contains(.fullScreen) ?? false
            if isFullscreen.wrappedValue != value { isFullscreen.wrappedValue = value }
        }

        func stopObserving() {
            NotificationCenter.default.removeObserver(self)
            observedWindow = nil
        }
    }
}
