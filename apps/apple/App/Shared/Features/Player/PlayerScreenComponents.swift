import AppDesignKit
import PlaybackKit
import SwiftUI

/// 播放准备态的全屏起播幕布：
/// - 带卡片锚点（`launchOrigin.sourceRect != nil`）：缩略图从卡片原位弹簧放大铺满视窗，圆角同步归零；
/// - 仅带剧照（详情主播放钮 / 多版本）：已缓存剧照轻推入铺底，告别黑屏硬切；
/// - 无图兜底（本地文件 / 直连 URL / 播中连播）：纯黑幕布；
/// - **280 ms 延迟显现加载圈**：秒播（<250 ms 出首帧）全程不弹转圈，超过 280 ms 才柔和浮现
///   玻璃加载圈、片名与取消按钮；解析失败态则立即展示错误与重试。
struct PlayerLoadingLayer: View {
    let preparation: PlaybackPreparation
    var launchOrigin: PlaybackLaunchOrigin? = nil
    /// 准备态（解析地址）时的取消入口；引擎 open 阶段（PlayerScreen 内部）传 nil，
    /// 那段由 PlaybackController 管，用户可点 HUD「×」走 closePlayer 退出。
    let onCancel: (() -> Void)?
    /// 失败态的重试入口；loading 态可传 nil。
    let onRetry: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 卡片原位放大展开标志：挂载后下一帧置 true，触发从 `sourceRect` 到全屏的平滑插值。
    @State private var isExpanded = false
    /// 剧照推入 settled 标志（无卡片坐标时驱动 `1.03 → 1.0` 轻推入）。
    @State private var isBackdropSettled = false
    /// 超过 280 ms 仍处于 loading 态时才置 true，防止秒播时转圈一闪而过。
    @State private var showsLoadingChrome = false

    private var isFailed: Bool {
        if case .failed = preparation { return true }
        return false
    }

    var body: some View {
        GeometryReader { proxy in
            let containerSize = proxy.size
            // 把 `PlaybackLaunchSpace.name` 坐标系下的源矩形精确折算到当前全屏覆盖层局部坐标：
            // iOS 灵动岛/顶部安全区或 macOS 工具栏收起造成原点偏移时，仍保证首帧像素级对齐。
            let overlayOrigin = proxy.frame(in: .named(PlaybackLaunchSpace.name)).origin
            let localSourceRect = launchOrigin?.sourceRect.map {
                $0.offsetBy(dx: -overlayOrigin.x, dy: -overlayOrigin.y)
            }
            let cardRect = reduceMotion
                ? nil
                : PlaybackLaunchTiming.clampedCardRect(localSourceRect, in: containerSize)

            ZStack {
                if let cardRect, let origin = launchOrigin {
                    cardZoomBackdrop(origin: origin, sourceRect: cardRect, containerSize: containerSize)
                } else if let origin = launchOrigin, origin.artworkURL != nil {
                    fullBackdropCurtain(origin: origin, containerSize: containerSize)
                } else {
                    Color.black
                }

                statusContent
            }
            .frame(width: containerSize.width, height: containerSize.height)
            .clipped()
        }
        .ignoresSafeArea()
        .onAppear {
            if reduceMotion {
                isExpanded = true
                isBackdropSettled = true
            } else {
                // 让 SwiftUI 先提交一帧源位置几何，再在下一帧启动原位放大/推入动画。
                DispatchQueue.main.async {
                    withAnimation(Motion.playbackZoom) {
                        isExpanded = true
                    }
                    withAnimation(Motion.standard) {
                        isBackdropSettled = true
                    }
                }
            }
        }
        .task(id: launchOrigin?.id) {
            showsLoadingChrome = false
            guard !isFailed else {
                showsLoadingChrome = true
                return
            }
            do {
                try await Task.sleep(for: PlaybackLaunchTiming.spinnerRevealDelay)
            } catch {
                return
            }
            if reduceMotion {
                showsLoadingChrome = true
            } else {
                withAnimation(Motion.standard) {
                    showsLoadingChrome = true
                }
            }
        }
    }

    @ViewBuilder
    private func cardZoomBackdrop(
        origin: PlaybackLaunchOrigin,
        sourceRect: CGRect,
        containerSize: CGSize
    ) -> some View {
        let targetWidth = isExpanded ? containerSize.width : sourceRect.width
        let targetHeight = isExpanded ? containerSize.height : sourceRect.height
        let centerX = isExpanded ? containerSize.width / 2 : sourceRect.midX
        let centerY = isExpanded ? containerSize.height / 2 : sourceRect.midY
        let radius = isExpanded ? 0 : origin.cornerRadius

        // 暗场底幕随卡片放大同步压暗背后详情页，避免展开边缘露底。
        Color.black
            .opacity(isExpanded ? 1 : 0)
            .animation(Motion.playbackZoom, value: isExpanded)

        ZStack {
            Color.black
            if let url = origin.artworkURL {
                RemoteImage(
                    url: url,
                    authHeader: origin.artworkAuthHeader,
                    maxPixelSize: origin.artworkMaxPixelSize,
                    fadeAnimation: nil
                )
                .frame(width: targetWidth, height: targetHeight)
                .clipped()
            }
            // 仅在慢网出现加载圈或失败时加深压暗与轻模糊，确保文字/转圈高可读；
            // 秒播期间保持清晰剧照直接交叉融出首帧，观感最通透。
            Color.black
                .opacity((showsLoadingChrome || isFailed) ? 0.56 : 0.16)
                .motion(Motion.standard, value: showsLoadingChrome || isFailed)
        }
        .frame(width: targetWidth, height: targetHeight)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .position(x: centerX, y: centerY)
    }

    @ViewBuilder
    private func fullBackdropCurtain(
        origin: PlaybackLaunchOrigin,
        containerSize: CGSize
    ) -> some View {
        ZStack {
            Color.black
            if let url = origin.artworkURL {
                RemoteImage(
                    url: url,
                    authHeader: origin.artworkAuthHeader,
                    maxPixelSize: origin.artworkMaxPixelSize,
                    fadeAnimation: nil
                )
                .frame(width: containerSize.width, height: containerSize.height)
                .clipped()
                .blur(radius: (showsLoadingChrome || isFailed) ? 18 : 6)
                .scaleEffect(isBackdropSettled ? 1.0 : 1.04)
                .motion(Motion.standard, value: showsLoadingChrome || isFailed)
            }
            Color.black
                .opacity((showsLoadingChrome || isFailed) ? 0.58 : 0.28)
                .motion(Motion.standard, value: showsLoadingChrome || isFailed)
        }
    }

    @ViewBuilder
    private var statusContent: some View {
        VStack(spacing: 18) {
            switch preparation {
            case .loading(let title):
                if showsLoadingChrome {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.white.opacity(0.82))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                    if let onCancel {
                        PlayerGlassCancelButton(action: onCancel)
                    }
                }
            case .failed(let title, let error):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.red)
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.82))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                Text(error)
                    .font(.caption.monospaced())
                    .foregroundStyle(.red.opacity(0.9))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                    .textSelection(.enabled)
                HStack(spacing: 12) {
                    if let onCancel {
                        PlayerGlassCancelButton(action: onCancel)
                    }
                    if let onRetry {
                        Button(action: onRetry) {
                            Label(UIStrings.retry, systemImage: "arrow.clockwise")
                                .font(.callout.weight(.semibold))
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.red)
                    }
                }
            }
        }
        .padding(30)
        .transition(.opacity)
    }
}

/// 液态玻璃取消按钮，loading 层 loading/failed 两态共用。
private struct PlayerGlassCancelButton: View {
    let action: () -> Void
    var body: some View {
        Button("取消", action: action)
            .buttonStyle(.plain)
            .font(.callout.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .glassEffect(.regular.interactive(), in: Capsule())
    }
}

struct PlayerVideoSurface: View {
    let engine: (any PlaybackEngine)?
    let title: String
    let setupError: String?
    /// 关闭流程中置 false：停播到 dismiss 之间引擎已空，占位图（画中画样式
    /// 图标 + 标题）若照常渲染会裸露闪现，此时落到底层纯黑即可。
    var showsPlaceholder: Bool = true

    @ViewBuilder
    var body: some View {
        if let engine {
            // 画面视图由内核适配器自己造（attach / resize / 帧驱动都在它内部）。
            // 换片会换引擎实例，视图必须跟着引擎身份重建——SwiftUI 复用旧视图时
            // 新引擎不会 attach（无渲染循环 → 无状态事件 → UI 卡在 idle）。
            engine.makeSurfaceView()
                .id(ObjectIdentifier(engine))
                .ignoresSafeArea()
        } else if showsPlaceholder {
            VStack(spacing: 14) {
                Image(systemName: "play.rectangle.on.rectangle")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.white.opacity(0.5))
                Text(title)
                    .foregroundStyle(.white.opacity(0.7))
                if let setupError {
                    Text(setupError)
                        .font(.caption.monospaced())
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .padding(.horizontal, 40)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(30)
        }
    }
}

struct PlayerPlaybackErrorBadge: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack {
            Spacer()
            GlassEffectContainer(spacing: 14) {
                PlayerHUDPanel(in: RoundedRectangle(cornerRadius: 18)) {
                    HStack(spacing: 14) {
                        Label(controller.state.lastError ?? controller.setupError ?? "播放出错",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(PlayerHUDPalette.primary, Color.red)
                        Button(action: app.retryPlayback) {
                            Label(UIStrings.retry, systemImage: "arrow.clockwise")
                                .font(.callout.weight(.semibold))
                                .padding(.horizontal, 4)
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.red)
                        .disabled(controller.lastRequest == nil || app.playbackPreparation != nil)
                    }
                    .padding(12)
                }
            }
            .padding(.bottom, 140)
        }
    }
}

/// 长按右键临时 2 倍速的提示徽章（「▶▶ 2.0x」胶囊，对齐 bilibili 式样）。
/// 不挂在 HUD 里：加速期间 HUD 保持原显隐状态（可能整层隐藏），徽章独立浮在顶部中央。
/// 常挂载 + `.opacity` 切换——macOS 上 `.transition` 的移除不被动画化（见 PlayerScreen 注释）。
struct PlayerHoldFastForwardBadge: View {
    @Environment(PlaybackController.self) private var controller

    private var isShowing: Bool { controller.isHoldFastForwarding }

    var body: some View {
        PlayerHUDPanel(in: Capsule()) {
            HStack(spacing: 6) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 11, weight: .bold))
                Text(String(format: "%.1fx", controller.rate))
                    .font(.system(size: 14, weight: .semibold))
                    .monospacedDigit()
            }
            // 与跳过按钮一样直接取样视频，文字和图标需随玻璃明暗翻转。
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
        }
        .opacity(isShowing ? 1 : 0)
        .scaleEffect(isShowing ? 1 : 0.92)
        .motion(Motion.standard, value: isShowing)
        .allowsHitTesting(false)
        .accessibilityHidden(!isShowing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("2 倍速快进中")
    }
}

struct PlayerScreenshotToast: View {
    let message: String?

    var body: some View {
        VStack {
            Spacer()
            if let message {
                PlayerHUDPanel(in: Capsule()) {
                    Text(message)
                        .font(.callout)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .foregroundStyle(PlayerHUDPalette.primary)
                }
                .padding(.bottom, 120)
            }
        }
        .allowsHitTesting(false)
    }
}
