import AppDesignKit
import CoreModel
import JellyfinKit
import MetadataKit
import SwiftUI

// MARK: - 播放主按钮样式（横幅深色底上的白底胶囊）

/// macOS 上 plain Button 的默认悬停会叠一层白，白底按钮会「看起来没了」；
/// 这里自己画悬停/按下，并关掉系统 hover 效果。
struct DetailPlayButtonStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .buttonStyle(DetailPlayChromeButtonStyle())
            #if os(macOS)
            .buttonBorderShape(.capsule)
            #endif
    }
}

private struct DetailPlayChromeButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(isEnabled && configuration.isPressed ? -0.06 : 0)
            .opacity(isEnabled && configuration.isPressed ? 0.92 : 1)
            #if os(macOS)
            .modifier(PointingHandCursor(enabled: isEnabled))
            #endif
    }
}

#if os(macOS)
/// 悬停时把光标换成小手。
///
/// `NSCursor.push()` / `pop()` 是一个栈，**必须配平**：视图在悬停中被移除时
/// （返回上一页、`canTogglePlayed` 翻转把「已看过」钮摘掉、切季重建列表）
/// `onHover(false)` 不会再来，`pop()` 就永远不执行——小手光标会一直留在屏幕上，
/// 直到别处的 push/pop 偶然把栈撞回来。所以 `onDisappear` 也要兜一次，
/// 并用 `pushed` 标志保证只 pop 自己压进去的那一层。
private struct PointingHandCursor: ViewModifier {
    var enabled: Bool = true
    @State private var pushed = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                if hovering, enabled {
                    guard !pushed else { return }
                    pushed = true
                    NSCursor.pointingHand.push()
                } else {
                    pop()
                }
            }
            .onChange(of: enabled) { _, newValue in
                if !newValue { pop() }
            }
            .onDisappear(perform: pop)
    }

    private func pop() {
        guard pushed else { return }
        pushed = false
        NSCursor.pop()
    }
}
#endif

// MARK: - 横向选集卡（点选中，不直接播放）

/// 详情页剧集横向选集：剧照 + 集号/标题 + 进度；点击更新选中态，双击直接播放。
struct EpisodeSelectCard: View {
    let episode: MediaItem
    let server: (any MediaServer)?
    /// 展示用标题（TMDB 优先；占位名会被真标题顶掉）。调用方已解析好。
    let displayTitle: String
    /// 展示用简介（tooltip 用）。nil = 没有。
    let displayOverview: String?
    /// 已解析好的剧照取图目标（服务端 / TMDB 的 still_path，由调用方按策略定）。
    let thumbTarget: (url: URL?, authHeader: String?)
    let isSelected: Bool
    var anchorRegistry: SelectedLaunchAnchorRegistry? = nil
    var anchorSlotKey: String? = nil
    var onSelect: () -> Void
    var onPlay: ((PlaybackLaunchOrigin) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var thumbRectBox = LaunchRectBox()

    private var cardWidth: CGFloat { Metrics.episodeCardWidth }
    private var thumbHeight: CGFloat { Metrics.episodeThumbHeight }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomLeading) {
                    RemoteImage(url: thumbTarget.url, authHeader: thumbTarget.authHeader, maxPixelSize: 400)
                        .aspectRatio(16 / 9, contentMode: .fill)
                        .frame(width: cardWidth, height: thumbHeight)
                        .clipped()

                    LinearGradient(
                        colors: [.black.opacity(0.55), .clear],
                        startPoint: .bottom,
                        endPoint: .center
                    )

                    if episode.playState?.played == true {
                        // 中性强调色：实底 + **反色**勾。原来写的是 `.foregroundStyle(.white, .tint)`，
                        // tint 变 `.primary` 之后勾与圆同色（深色模式下白圆白勾）等于消失，
                        // 所以改用 `AppAccent.solid` / `onSolid` 这一对，两种外观都自适应。
                        Image(systemName: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(AppAccent.solid, AppAccent.onSolid)
                            .padding(8)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    }

                    progressTrack
                        .frame(height: 3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
                .frame(width: cardWidth, height: thumbHeight)
                .clipShape(.rect(cornerRadius: Metrics.episodeCardRadius))
                .capturePlaybackLaunchRect(into: thumbRectBox) { rect in
                    syncSelectedAnchor(rect: rect)
                }
                .onChange(of: isSelected) { _, selected in
                    if selected {
                        syncSelectedAnchor(rect: thumbRectBox.rect)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: Metrics.episodeCardRadius)
                        .strokeBorder(
                            isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.primary.opacity(hovering ? 0.22 : 0)),
                            lineWidth: isSelected ? 2.5 : 1
                        )
                }

                VStack(alignment: .leading, spacing: 2) {
                    if let label = episode.episodeLabel {
                        Text(label)
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    }
                    Text(displayTitle)
                        .font(.footnote.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        // `reservesSpace`：标题恒占两行的高度。轨道里每张卡的高度因此**恒定**，
                        // 占位卡（同结构）才能与之严格对齐——横向 ScrollView 里 LazyHStack 的
                        // 高度是按已实现的子视图算的，高度不齐的卡片会让矮的那张定下整条轨道的高度，
                        // 高出的部分被裁掉（实测：占位卡的日期行被裁成半行）。
                        .lineLimit(2, reservesSpace: true)
                        .frame(width: cardWidth, alignment: .leading)
                        .multilineTextAlignment(.leading)
                }
            }
            .frame(width: cardWidth, alignment: .topLeading)
            // 抬升选中 + 悬停都触发（选中卡持续浮起），与全站网格卡同一组件。
            .hoverLift(active: isSelected || hovering, reduceMotion: reduceMotion)
        }
        .buttonStyle(.plain)
        // 分集简介做 tooltip：卡片本身放不下（宽度固定、标题已占两行），
        // 而简介是用户点开某一集前最想看的信息。macOS 上是悬停提示。
        .help(displayOverview ?? "")
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                onPlay?(currentLaunchOrigin())
            }
        )
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint("轻点以选中，双击直接播放")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder
    private var progressTrack: some View {
        let progress = episodeProgress
        if progress > 0.02, episode.playState?.played != true {
            // 轨道宽度就是定死的 `cardWidth`，直接乘比例，不用 GeometryReader——
            // 横向 LazyHStack 里每张卡塞一个测量器会多出一轮布局往返，
            // 而它测出来的就是我们已经知道的那个常量（同 `StillCard.progressTrack`）。
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.white.opacity(0.22))
                Rectangle()
                    .fill(.tint)
                    .frame(width: cardWidth * progress)
            }
            .frame(width: cardWidth, height: 3)
        }
    }

    private var episodeProgress: Double {
        guard let state = episode.playState else { return 0 }
        if state.percentage > 0 {
            return min(max(state.percentage, 0), 1)
        }
        guard let runtime = episode.runtimeSeconds, runtime > 0 else { return 0 }
        return min(max(state.positionSeconds / runtime, 0), 1)
    }

    private func currentLaunchOrigin() -> PlaybackLaunchOrigin {
        .card(
            rect: thumbRectBox.rect,
            cornerRadius: Metrics.episodeCardRadius,
            artwork: thumbTarget,
            maxPixelSize: 400
        )
    }

    private func syncSelectedAnchor(rect: CGRect) {
        guard isSelected, let anchorRegistry, let anchorSlotKey else { return }
        anchorRegistry.update(
            slotKey: anchorSlotKey,
            itemID: episode.id,
            rect: rect,
            cornerRadius: Metrics.episodeCardRadius,
            artwork: thumbTarget,
            maxPixelSize: 400
        )
    }

    private var accessibilityLabelText: String {
        var parts: [String] = []
        if let label = episode.episodeLabel { parts.append(label) }
        parts.append(episode.name)
        if episode.playState?.played == true {
            parts.append("已看完")
        } else if episodeProgress > 0.02 {
            parts.append("已播放 \(Int(episodeProgress * 100))%")
        }
        if isSelected { parts.append("已选中") }
        return parts.joined(separator: "，")
    }
}

// MARK: - 占位（库里没有的集）

/// 选集轨道里的占位卡：库里还没有这一集，但来源（TMDB 季数据 / Bangumi 章节）说它有。
///
/// 配置了 TMDB API Key 时传入 `onSelect`，允许点击选中查看 TMDB 补全信息并通过主按钮
/// 跳转 MoviePilot 搜索下载；未配置时 `onSelect == nil`，保持不可点击的静态占位卡。
///
/// 与 `EpisodeSelectCard` **同宽同高同结构**（图 + 集标 + 两行标题），横向 `LazyHStack`
/// 中两种卡高度严格对齐，日期画在图左下角。
struct EpisodePlaceholderCard: View {
    let placeholder: EpisodePlaceholder
    /// 已解析好的剧照取图目标：TMDB 的 `still_path` 优先，没有时是**剧集自己的横版图**
    /// （与首页「继续观看」同一条取图链，由 `DetailViewModel.placeholderThumbTarget` 决定）。
    let thumbTarget: (url: URL?, authHeader: String?)
    var isSelected: Bool = false
    var onSelect: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    private var cardWidth: CGFloat { Metrics.episodeCardWidth }
    private var thumbHeight: CGFloat { Metrics.episodeThumbHeight }

    var body: some View {
        Group {
            if let onSelect {
                Button(action: onSelect) {
                    cardContent
                        .hoverLift(active: isSelected || hovering, reduceMotion: reduceMotion)
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabelText)
                .accessibilityHint("轻点以查看该集信息")
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            } else {
                cardContent
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilityLabelText)
            }
        }
        // 与本地分集卡一致：简介做悬停提示（占位没有简介时说明为什么点不动）。
        .help(helpText)
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                RemoteImage(url: thumbTarget.url, authHeader: thumbTarget.authHeader, maxPixelSize: 400)
                    .aspectRatio(16 / 9, contentMode: .fill)
                    .frame(width: cardWidth, height: thumbHeight)
                    .clipped()

                // 底部渐隐：日期压在图上也要读得清（与本地卡那条进度轨的渐隐同款）。
                LinearGradient(
                    colors: [.black.opacity(0.62), .clear],
                    startPoint: .bottom,
                    endPoint: .center
                )

                Text(reasonText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.45), in: Capsule())
                    .padding(8)

                if let schedule = scheduleText {
                    Text(schedule)
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
            }
            .frame(width: cardWidth, height: thumbHeight)
            .clipShape(.rect(cornerRadius: Metrics.episodeCardRadius))
            .overlay {
                RoundedRectangle(cornerRadius: Metrics.episodeCardRadius)
                    .strokeBorder(
                        isSelected
                            ? AnyShapeStyle(.tint)
                            : AnyShapeStyle(Color.primary.opacity(onSelect != nil && hovering ? 0.22 : 0)),
                        lineWidth: isSelected ? 2.5 : 1
                    )
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(placeholder.episodeLabel)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                Text(placeholder.displayTitle)
                    .font(.footnote.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    // 与本地卡同一句：标题恒占两行，两种卡的高度因此严格相等。
                    .lineLimit(2, reservesSpace: true)
                    .frame(width: cardWidth, alignment: .leading)
                    .multilineTextAlignment(.leading)
            }
        }
        .frame(width: cardWidth, alignment: .topLeading)
    }

    private var reasonText: String {
        switch placeholder.reason {
        case .notAired: "未播出"
        case .notInLibrary: "未入库"
        }
    }

    /// 日期：未播出 → 播出日期；未入库且日期已知 → 已播出日期；日期未知 → 不显示。
    private var scheduleText: String? {
        guard let airDate = placeholder.airDate else { return nil }
        let day = Self.dayText(airDate)
        return placeholder.reason == .notAired ? "\(day) 播出" : "\(day) 已播出"
    }

    /// 「MM-dd」。**不用 `DateFormatter` 静态实例**（Swift 6 下非 Sendable 的静态属性
    /// 过不了严格并发），也不用 `.formatted`：后者按地区把分隔符改成 `10/11` 或 `11.10`，
    /// 而这一行是固定格式的信息行，不该随语言环境变形。
    private static func dayText(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.month, .day], from: date)
        return String(format: "%02d-%02d", parts.month ?? 0, parts.day ?? 0)
    }

    private var helpText: String {
        let overview = placeholder.overview?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let overview, !overview.isEmpty { return overview }
        return placeholder.reason == .notAired ? "尚未播出" : "尚未入库，暂时无法播放"
    }

    private var accessibilityLabelText: String {
        var parts = [placeholder.episodeLabel, placeholder.displayTitle, reasonText]
        if let schedule = scheduleText { parts.append(schedule) }
        if isSelected { parts.append("已选中") }
        return parts.joined(separator: "，")
    }
}

// MARK: - TMDB 同系列电影占位（片库未入库）

/// 电影详情页「同系列」轨道里的未入库卡：TMDB 合集有这部电影，但当前片库没有。
///
/// 配置了 TMDB API Key 时传入 `onSelect`，允许点击查看该片的 TMDB 补全详情；
/// 未配置时 `onSelect == nil`，保持静态占位卡。
/// 与 `EpisodeSelectCard` 同宽同高同文字块高度（不显示额外的行，年份压在图上）。
struct MovieCollectionPlaceholderCard: View {
    let title: String
    let year: Int?
    let overview: String?
    let thumbTarget: (url: URL?, authHeader: String?)
    var isSelected: Bool = false
    var onSelect: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    private var cardWidth: CGFloat { Metrics.episodeCardWidth }
    private var thumbHeight: CGFloat { Metrics.episodeThumbHeight }

    var body: some View {
        Group {
            if let onSelect {
                Button(action: onSelect) {
                    cardContent
                        .hoverLift(active: isSelected || hovering, reduceMotion: reduceMotion)
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabelText)
                .accessibilityHint("轻点以查看 TMDB 详情")
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            } else {
                cardContent
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilityLabelText)
            }
        }
        .help(helpText)
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                RemoteImage(url: thumbTarget.url, authHeader: thumbTarget.authHeader, maxPixelSize: 400)
                    .aspectRatio(16 / 9, contentMode: .fill)
                    .frame(width: cardWidth, height: thumbHeight)
                    .clipped()

                LinearGradient(
                    colors: [.black.opacity(0.62), .clear],
                    startPoint: .bottom,
                    endPoint: .center
                )

                Text("未入库")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.45), in: Capsule())
                    .padding(8)

                if let year {
                    Text(String(year))
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
            }
            .frame(width: cardWidth, height: thumbHeight)
            .clipShape(.rect(cornerRadius: Metrics.episodeCardRadius))
            .overlay {
                RoundedRectangle(cornerRadius: Metrics.episodeCardRadius)
                    .strokeBorder(
                        isSelected
                            ? AnyShapeStyle(.tint)
                            : AnyShapeStyle(Color.primary.opacity(onSelect != nil && hovering ? 0.22 : 0)),
                        lineWidth: isSelected ? 2.5 : 1
                    )
            }

            Text(title)
                .font(.footnote.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(.primary)
                .lineLimit(2, reservesSpace: true)
                .frame(width: cardWidth, alignment: .leading)
                .multilineTextAlignment(.leading)
        }
        .frame(width: cardWidth, alignment: .topLeading)
    }

    private var helpText: String {
        let text = overview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !text.isEmpty { return text }
        return onSelect == nil ? "片库未收录，暂时无法播放" : "片库未收录，轻点查看 TMDB 详情"
    }

    private var accessibilityLabelText: String {
        var parts = [title, "未入库"]
        if let year { parts.append(String(year)) }
        if isSelected { parts.append("已选中") }
        return parts.joined(separator: "，")
    }
}

// MARK: - 每 30 集一个分区（分区选择条）

/// 详情页选集的分区条：一季超过 30 集时出现在轨道上方，配合「轨道只渲染当前分区」使用。
///
/// 它只管「有哪些分区、当前哪个、点了哪个」——轨道顺序、选中态都不在这里。
/// 点分区**不改选中集**：分区是浏览维度，顶部播放钮播的仍是选中集（与改动前一致）。
struct EpisodeChunkBar: View {
    /// 已按展示顺序排好的分区（倒序时整体反着来）。
    let chunks: [EpisodeChunk]
    /// 当前分区序号（是 `EpisodeChunk.index`，不是数组下标——倒序时两者不同向）。
    let activeIndex: Int
    /// 排序方向。翻转时 `chunks` 整体反序而 `activeIndex` 不变，当前胶囊可能被甩出
    /// 视野——所以要按它再锚定一次（不能只监听 `activeIndex`）。
    let sortAscending: Bool
    /// 左缘留白：与轨道内容左缘对齐（调用方传 `\.contentLeading`）。
    let leadingInset: CGFloat
    var onSelect: (EpisodeChunk) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(chunks) { chunk in
                        Button {
                            onSelect(chunk)
                        } label: {
                            OptionChip(title: chunk.rangeLabel, selected: chunk.index == activeIndex)
                        }
                        .buttonStyle(.plain)
                        .help(chunk.accessibilityLabel)
                        .accessibilityLabel(chunk.accessibilityLabel)
                        .accessibilityAddTraits(
                            chunk.index == activeIndex ? [.isButton, .isSelected] : .isButton
                        )
                        .id(chunk.index)
                    }
                }
                .padding(.horizontal, leadingInset)
                .padding(.vertical, 2)
            }
            .fixedSize(horizontal: false, vertical: true)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            // 「自动停在选中集那一段」不能只发生在数据上：分区多到一屏放不下时
            // （千集长番 ~37 段），当前段还得滚进视野，否则用户在条上根本看不见它。
            .onAppear { scroll(to: activeIndex, proxy: proxy, animated: false) }
            .onChange(of: activeIndex) { _, newValue in
                scroll(to: newValue, proxy: proxy, animated: true)
            }
            .onChange(of: sortAscending) { _, _ in
                // 反序后当前胶囊可能落在屏外，立刻重新锚定（不带动画，避免和轨道重建抢拍）。
                scroll(to: activeIndex, proxy: proxy, animated: false)
            }
        }
    }

    private func scroll(to index: Int, proxy: ScrollViewProxy, animated: Bool) {
        guard chunks.contains(where: { $0.index == index }) else { return }
        if animated, !reduceMotion {
            withAnimation(Motion.standard) { proxy.scrollTo(index, anchor: .center) }
        } else {
            proxy.scrollTo(index, anchor: .center)
        }
    }
}

// MARK: - 详情页章节卡（点章节 = 从该章起点播放）

/// 电影详情页章节轨道的卡片：16:9 缩略图 + 左下角章节名 / 起点 + 右下角播放符号。
/// 点整张卡直接播（与截图的章节条交互一致），不是只改选中态。
struct DetailChapterCard: View {
    let chapter: DetailChapter
    let thumbTarget: (url: URL?, authHeader: String?)
    let onPlay: (PlaybackLaunchOrigin) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var thumbRectBox = LaunchRectBox()

    private var cardWidth: CGFloat { Metrics.episodeCardWidth }
    private var thumbHeight: CGFloat { Metrics.episodeThumbHeight }
    private var title: String {
        let trimmed = chapter.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "章节 \(chapter.id + 1)" : trimmed
    }

    var body: some View {
        Button {
            let origin = PlaybackLaunchOrigin.card(
                rect: thumbRectBox.rect,
                cornerRadius: Metrics.episodeCardRadius,
                artwork: thumbTarget,
                maxPixelSize: 400
            )
            onPlay(origin)
        } label: {
            ZStack(alignment: .bottomLeading) {
                RemoteImage(url: thumbTarget.url, authHeader: thumbTarget.authHeader,
                            maxPixelSize: 400)
                    .aspectRatio(16 / 9, contentMode: .fill)
                    .frame(width: cardWidth, height: thumbHeight)
                    .clipped()

                LinearGradient(
                    colors: [.black.opacity(0.78), .black.opacity(0.18), .clear],
                    startPoint: .bottom,
                    endPoint: .top
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(chapter.timeLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                }
                .padding(10)
                .frame(maxWidth: cardWidth - 44, alignment: .leading)
            }
            .frame(width: cardWidth, height: thumbHeight)
            .clipShape(.rect(cornerRadius: Metrics.episodeCardRadius))
            .capturePlaybackLaunchRect(into: thumbRectBox)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(10)
            }
            .overlay {
                RoundedRectangle(cornerRadius: Metrics.episodeCardRadius)
                    .strokeBorder(Color.primary.opacity(hovering ? 0.22 : 0), lineWidth: 1)
            }
            .hoverLift(active: hovering, reduceMotion: reduceMotion)
        }
        .buttonStyle(.plain)
        .help("从 \(chapter.timeLabel) 开始播放：\(title)")
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，\(chapter.timeLabel)")
        .accessibilityHint("从该章节开始播放")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - 详情页剧照卡（TMDB `images.backdrops`）

/// 一张 16:9 横版剧照。没有文字盖在图上——这一栏是「看画面」的，标题已由
/// 上方的「剧照」栏头承担（与截图里的三张并排一致）。
struct DetailStillCard: View {
    let target: (url: URL?, authHeader: String?)
    let width: CGFloat

    var body: some View {
        RemoteImage(url: target.url, authHeader: target.authHeader, maxPixelSize: 1000)
            .aspectRatio(16 / 9, contentMode: .fill)
            .frame(width: width, height: width * 9 / 16)
            .clipped()
            .clipShape(.rect(cornerRadius: Metrics.cardRadius))
            .overlay {
                RoundedRectangle(cornerRadius: Metrics.cardRadius)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            }
            .accessibilityLabel("剧照")
    }
}
