import CoreModel
import Foundation
import SwiftUI

/// 起播转场的根坐标系名称：挂载在 `RootView` 最外层，让卡片缩略图采集的 `CGRect`
/// 与 `PlayerLoadingLayer` 的全屏覆盖层共用同一原点（含 macOS 无工具栏/iOS 全屏安全区）。
enum PlaybackLaunchSpace {
    static let name = "ocplayer.playback.root"
}

/// 一次起播动画的视觉锚点：
/// - 有 `sourceRect`（剧集卡 / 电影合集卡 / 章节卡，或可视区内的选中卡）→ **原位放大展开**
/// - 无 `sourceRect` 但有 `artworkURL`（详情页主播放钮 / 多版本文件源）→ **剧照幕布轻推入**
/// - 两者皆无（本地文件 / 直连 URL / 连播下一集）→ **纯暗场轻推入**
struct PlaybackLaunchOrigin: Equatable, Sendable {
    let id: UUID
    /// 源缩略图在 `PlaybackLaunchSpace.name` 下的精确几何矩形；nil = 无卡片锚点。
    let sourceRect: CGRect?
    /// 源缩略图的圆角半径（原位放大期间平滑插值到 0）。
    let cornerRadius: CGFloat
    /// 源剧照 / 封面图源（传与卡片一致的 `artworkMaxPixelSize` 以直接命中内存缓存，零白闪）。
    let artworkURL: URL?
    let artworkAuthHeader: String?
    let artworkMaxPixelSize: Int?

    var isCardZoom: Bool { sourceRect != nil }

    init(
        id: UUID = UUID(),
        sourceRect: CGRect? = nil,
        cornerRadius: CGFloat = 0,
        artworkURL: URL? = nil,
        artworkAuthHeader: String? = nil,
        artworkMaxPixelSize: Int? = nil
    ) {
        self.id = id
        self.sourceRect = Self.sanitizedRect(sourceRect)
        self.cornerRadius = max(0, cornerRadius)
        self.artworkURL = artworkURL
        self.artworkAuthHeader = artworkAuthHeader
        self.artworkMaxPixelSize = artworkMaxPixelSize
    }

    /// 卡片缩略图原位放大锚点。若 `rect` 无效（例如尚未完成布局或退化为 0），
    /// 自动降级为同剧照的 `.backdrop` 推入，绝不从左上角 (0, 0) 畸变弹出。
    static func card(
        rect: CGRect,
        cornerRadius: CGFloat,
        artwork: (url: URL?, authHeader: String?),
        maxPixelSize: Int? = 400
    ) -> PlaybackLaunchOrigin {
        PlaybackLaunchOrigin(
            sourceRect: rect,
            cornerRadius: cornerRadius,
            artworkURL: artwork.url,
            artworkAuthHeader: artwork.authHeader,
            artworkMaxPixelSize: maxPixelSize
        )
    }

    /// 详情页剧照幕布推入锚点（无卡片几何，用于主播放钮 / 多版本播放 / 选中卡已滚出视口时）。
    static func backdrop(
        artwork: (url: URL?, authHeader: String?),
        maxPixelSize: Int? = 1600
    ) -> PlaybackLaunchOrigin {
        PlaybackLaunchOrigin(
            sourceRect: nil,
            cornerRadius: 0,
            artworkURL: artwork.url,
            artworkAuthHeader: artwork.authHeader,
            artworkMaxPixelSize: maxPixelSize
        )
    }

    private static func sanitizedRect(_ rect: CGRect?) -> CGRect? {
        guard let rect,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.width >= 24, rect.height >= 24
        else { return nil }
        return rect
    }
}

/// 起播动效与秒播加载态的纯时序策略（独立于视图，方便单测钉死所有边界）。
enum PlaybackLaunchTiming {
    /// 卡片原位放大时的最短保底等待：约 220 ms，让卡片展开基本贴合视窗后再交叉融出首帧，
    /// 防止本地 35 ms 极速出帧时卡片飞到一半就突然消失。
    static let cardZoomMinimumHold: Duration = .milliseconds(220)

    /// 延迟显现加载转圈的阈值：点击播放后前 280 ms 不弹转圈。
    /// 配合 liberika v0.4.0（~100–180 ms 秒播），用户全程看不到加载圈；
    /// 只有慢网 / 大文件超过 280 ms 仍未出首帧时才柔和浮现玻璃加载圈与取消按钮。
    static let spinnerRevealDelay: Duration = .milliseconds(280)

    /// 首帧探测的快轮询步长（前 2 秒内每 20 ms 查一次，秒播延迟误差 ≤20 ms）。
    static let fastPollInterval: Duration = .milliseconds(20)
    /// 超过快轮询窗口后退回 100 ms（弱网 / 卡顿长等期间几乎零开销）。
    static let fastPollWindow: Duration = .seconds(2)
    static let steadyPollInterval: Duration = .milliseconds(100)

    /// 首帧上屏后还要等多久才撤幕布：
    /// - 卡片原位放大且未开「减弱动态效果」：保底 220 ms，等放大接近到位再融出视频；
    /// - 无卡片放大（剧照推入 / 本地文件 / 减弱动态效果）：0 ms，首帧一到立刻揭幕。
    nonisolated static func minimumHold(
        for origin: PlaybackLaunchOrigin?,
        reduceMotion: Bool
    ) -> Duration {
        guard !reduceMotion, origin?.isCardZoom == true else { return .zero }
        return cardZoomMinimumHold
    }

    /// 按已等待时长选轮询间隔：前 2 s 用 20 ms 快检，之后退回 100 ms。
    nonisolated static func pollInterval(elapsed: Duration) -> Duration {
        elapsed < fastPollWindow ? fastPollInterval : steadyPollInterval
    }

    /// 校验源卡片矩形在当前根视窗内是否仍可见：
    /// 横向轨道里选中卡被用户滚出屏幕外时返回 `nil`，自动降级为剧照幕布推入，
    /// 避免卡片从屏幕外莫名飞进来。
    nonisolated static func clampedCardRect(
        _ rect: CGRect?,
        in containerSize: CGSize
    ) -> CGRect? {
        guard let rect,
              containerSize.width >= 100, containerSize.height >= 100,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.width >= 24, rect.height >= 24
        else { return nil }
        let bounds = CGRect(origin: .zero, size: containerSize)
        guard bounds.intersects(rect) else { return nil }
        // 至少有 25% 面积落在可见视窗内才从该卡片原位放大，否则边缘只露一条缝会显得突兀。
        let visible = bounds.intersection(rect)
        let visibleRatio = (visible.width * visible.height) / (rect.width * rect.height)
        guard visibleRatio >= 0.25 else { return nil }
        return rect
    }
}

/// 非 `@Observable` 的实时矩形引用容器（同 `PlayerScreen.TouchTranslationStore` 模式）：
/// 放进 `@State` 后跨 body 重算持久存活，滚动时 `.onGeometryChange` 写入 `rect`
/// **不会触发任何 SwiftUI 视图重绘**，点击瞬间读取即得最新坐标。
@MainActor
final class LaunchRectBox {
    var rect: CGRect = .zero
}

/// 详情页「当前选中卡片」的实时起播锚点登记表（非 `@Observable`，写入零重排）。
/// 让用户点主「播放 / 继续观看」按钮时，也能顺滑地从当前可视的选中剧集/电影卡原位放大；
/// 若选中卡已滚出视口或未命中当前播放条目，自动回退为详情剧照幕布推入。
@MainActor
final class SelectedLaunchAnchorRegistry {
    struct Entry {
        let itemID: MediaItem.ID
        let rect: CGRect
        let cornerRadius: CGFloat
        let artworkURL: URL?
        let artworkAuthHeader: String?
        let maxPixelSize: Int?
    }

    private var entries: [String: Entry] = [:]

    func update(
        slotKey: String,
        itemID: MediaItem.ID,
        rect: CGRect,
        cornerRadius: CGFloat,
        artwork: (url: URL?, authHeader: String?),
        maxPixelSize: Int? = 400
    ) {
        entries[slotKey] = Entry(
            itemID: itemID,
            rect: rect,
            cornerRadius: cornerRadius,
            artworkURL: artwork.url,
            artworkAuthHeader: artwork.authHeader,
            maxPixelSize: maxPixelSize
        )
    }

    func remove(slotKey: String) {
        entries.removeValue(forKey: slotKey)
    }

    /// 查找当前可播条目对应的可见选中卡片；优先命中仍在屏幕内（与 `viewport` 相交）的槽位。
    func bestOrigin(
        for itemID: MediaItem.ID,
        preferredSlot: String? = nil,
        viewportSize: CGSize
    ) -> PlaybackLaunchOrigin? {
        if let preferredSlot,
           let entry = entries[preferredSlot],
           entry.itemID == itemID,
           let rect = PlaybackLaunchTiming.clampedCardRect(entry.rect, in: viewportSize) {
            return .card(
                rect: rect,
                cornerRadius: entry.cornerRadius,
                artwork: (entry.artworkURL, entry.artworkAuthHeader),
                maxPixelSize: entry.maxPixelSize
            )
        }
        for entry in entries.values where entry.itemID == itemID {
            if let rect = PlaybackLaunchTiming.clampedCardRect(entry.rect, in: viewportSize) {
                return .card(
                    rect: rect,
                    cornerRadius: entry.cornerRadius,
                    artwork: (entry.artworkURL, entry.artworkAuthHeader),
                    maxPixelSize: entry.maxPixelSize
                )
            }
        }
        return nil
    }
}

private struct CapturePlaybackLaunchRectModifier: ViewModifier {
    let box: LaunchRectBox
    let onRectChange: (@MainActor (CGRect) -> Void)?

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(PlaybackLaunchSpace.name))
        } action: { newRect in
            box.rect = newRect
            onRectChange?(newRect)
        }
    }
}

extension View {
    /// 持续追踪视图在 `PlaybackLaunchSpace.name` 下的实时坐标到非观察盒子，零重绘开销。
    func capturePlaybackLaunchRect(
        into box: LaunchRectBox,
        onChange: (@MainActor (CGRect) -> Void)? = nil
    ) -> some View {
        modifier(CapturePlaybackLaunchRectModifier(box: box, onRectChange: onChange))
    }
}
