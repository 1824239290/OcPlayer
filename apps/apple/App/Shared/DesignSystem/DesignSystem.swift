import AppDesignKit
import BangumiKit
import CoreModel
import JellyfinKit
import SwiftUI

#if canImport(UIKit)
import UIKit
#endif

// MARK: - App 层设计系统（域模型相关部分）
//
// 纯 UI 的 token / 骨架 / 控件 / 布局 / 远程图管道已下沉到 `AppDesignKit` 包
// （只吃纯值，不碰域模型）。本文件只留**绑 Jellyfin/Bangumi 域模型**的薄适配：
// PosterCard / StillCard（MediaItem + MediaServer）、ItemTitleLogoView、
// BangumiStatusColor。新 Feature 的卡片请用 AppDesignKit 的原语拼，不要抄这里的
// 域绑定实现另起炉灶。
//
// 播放器 HUD 是一套**独立的视觉语言**（`PlayerHUDPalette` + 玻璃面板组件），
// 刻意不使用这里的 `Metrics` / `contentLeading` / `cardRadius`：HUD 是浮在视频
// 上的半透明层，有自己的圆角体系（7/8/14/18/22）和调色板。两套系统各管各的，
// 不要在播放器 HUD 里套 `Metrics.cardRadius`。

// MARK: - Bangumi 状态色（跨页面共享）

/// Bangumi 收藏状态 / 条目类型的颜色映射。
///
/// 之前散落在三个文件里各写一份 switch，改一处忘另外两处是迟早的事。
/// 集中到设计系统里，所有 Bangumi 页面共用同一组色值。
enum BangumiStatusColor {
    /// 收藏状态色：想看 / 在看 / 看过 / 搁置 / 抛弃。
    static func collection(_ type: BangumiCollectionType) -> Color {
        switch type {
        case .none: return .secondary
        case .wish: return .purple
        case .collect: return .green
        case .doing: return .blue
        case .onHold: return .orange
        case .dropped: return .gray
        }
    }

    /// 条目类型色：动画 / 书籍 / 音乐 / 游戏 / 三次元。
    static func subject(_ type: BangumiSubjectType) -> Color {
        switch type {
        case .none: return .gray
        case .anime: return .blue
        case .book: return .green
        case .music: return .pink
        case .game: return .purple
        case .real: return .orange
        }
    }

    /// 评分色。全站统一用橙色——之前详情页用 `.yellow`、Bangumi 用 `.orange`，
    /// 现在统一成橙色，和 Bangumi 官方评分色一致。
    static let rating: Color = .orange
}

extension ServerProfile {
    /// 缓存可见范围不等同于 UserId；它还属于特定产品和服务器。
    var imageCacheScope: String {
        let server = resolvedServerID.map { "server:" + $0 }
            ?? "profile:\(id):origin:\(baseURL.absoluteString)"
        // 长度前缀避免字段中的分隔符产生歧义。
        return [kind.rawValue, server, userID].map { "\($0.utf8.count):\($0)" }.joined()
    }
}

// MARK: - MediaItem → 图片 URL（要服务器会话，所以放 App 层）

extension MediaItem {
    enum CardImage {
        case primary
        case thumb
        case backdrop
        case logo
    }

    /// 带 `tag` 的图片地址（tag 让磁盘缓存自动失效）；`authHeader` 给 `RemoteImage` 用。
    ///
    /// **没有 tag 就不发请求**（返回 nil url）。服务端返回的 `ImageTags` 就是「这个条目
    /// 有没有这张图」的事实来源：Jellyfin/Emby 的列表与详情响应都会带上它，缺键 =
    /// 本来就没图。以前这里照样拼 URL，于是每个无图条目（手工建的**合集**、没头像的
    /// 演员、缺海报的老片）都白打一次 404 —— 实测日志里已累计十几条，而 `RemoteImage`
    /// 拿到 404 后显示的仍是同一块占位，**除了浪费一次请求没有任何差别**。
    /// 合集是这条规则的最大受益者：Jellyfin 新建的合集默认不带任何图，页面上每渲染
    /// 一次就 404 一次（同一会话里反复出现，见 `图片请求返回非 200` 日志）。
    func imageTarget(_ server: (any MediaServer)?, kind: CardImage, width: Int)
        -> (url: URL?, authHeader: String?) {
        let tag: String?
        let type: ItemImageType
        let targetItemID: String
        switch kind {
        case .primary:
            (tag, type, targetItemID) = (primaryImageTag, .primary, id)
        case .thumb:
            (tag, type, targetItemID) = (thumbImageTag, .thumb, id)
        case .backdrop:
            (tag, type, targetItemID) = (backdropImageTag, .backdrop, id)
        case .logo:
            (tag, type, targetItemID) = (logoImageTag, .logo, logoItemID)
        }
        if let url = FileLibraryArtwork.imageURL(forTag: tag, width: width) {
            return (url, nil)
        }
        guard let server else { return (nil, nil) }
        guard tag != nil else { return (nil, server.authorizationHeader) }
        let url = try? server.imageURL(itemID: targetItemID, type: type, maxWidth: width, tag: tag)
        let authHeader = url.flatMap { Self.isSameOrigin($0, as: server.profile.baseURL) ? server.authorizationHeader : nil }
        return (url, authHeader)
    }

    private static func isSameOrigin(_ lhs: URL, as rhs: URL) -> Bool {
        guard let lhsScheme = lhs.scheme?.lowercased(),
              let rhsScheme = rhs.scheme?.lowercased(),
              lhsScheme == rhsScheme,
              let lhsHost = lhs.host?.lowercased(),
              let rhsHost = rhs.host?.lowercased(),
              lhsHost == rhsHost else {
            return false
        }
        func effectivePort(for url: URL, scheme: String) -> Int? {
            if let port = url.port { return port }
            switch scheme {
            case "http": return 80
            case "https": return 443
            default: return nil
            }
        }
        return effectivePort(for: lhs, scheme: lhsScheme) == effectivePort(for: rhs, scheme: rhsScheme)
    }

    /// 分集缩略图：优先使用集自己的 Thumb / Primary 图。
    /// 没有分集图时保留中性占位，避免把剧集海报误认成某一集的剧照。
    func episodeThumbTarget(_ server: (any MediaServer)?, width: Int)
        -> (url: URL?, authHeader: String?) {
        // Prefer the episode's own still. The parent series poster is deliberately
        // not used here: showing it beside an episode title looks like a wrong match.
        if thumbImageTag != nil {
            return imageTarget(server, kind: .thumb, width: width)
        }
        if primaryImageTag != nil {
            return imageTarget(server, kind: .primary, width: width)
        }
        // Keep a neutral placeholder when the episode has no image. A parent
        // series poster would imply that it belongs to this particular episode.
        return (nil, server?.authorizationHeader)
    }

    /// 首页「继续播放 / 接下来看」剧照卡：Jellyfin Web 同款取图链
    /// （`MediaItem.homeStillImageChoice`，横版 Thumb/Backdrop 优先）。
    /// 详情页分集列表仍走 `episodeThumbTarget` —— 那里展示父级图会像串了集。
    func homeStillImageTarget(_ server: (any MediaServer)?, width: Int)
        -> (url: URL?, authHeader: String?) {
        guard let choice = homeStillImageChoice else {
            return (nil, server?.authorizationHeader)
        }
        if let url = FileLibraryArtwork.imageURL(forTag: choice.tag, width: width) {
            return (url, nil)
        }
        guard let server else {
            return (nil, nil)
        }
        let type: ItemImageType
        switch choice.kind {
        case .primary: type = .primary
        case .thumb: type = .thumb
        case .backdrop: type = .backdrop
        }
        let url = try? server.imageURL(itemID: choice.itemID, type: type, maxWidth: width, tag: choice.tag)
        let authHeader = url.flatMap { Self.isSameOrigin($0, as: server.profile.baseURL) ? server.authorizationHeader : nil }
        return (url, authHeader)
    }
}

/// 条目标题 Logo / 文本标题视图：优先展示透明艺术字 ClearLogo，未配置或加载失败时优雅回退为文字标题。
/// 标题 Logo 图（失败回退文字标题）。
///
/// **为什么不是 `RemoteImage`**：它是「框锚定」组件——布局尺寸由占位矩形（外部
/// 提议）决定、位图走 overlay 不反哺布局；而 Logo 是「图锚定」——视图尺寸随
/// 位图自然大小（上限封顶），海报/标题列要与图底边对齐，占位列（骨架→文字）
/// 也不是 RemoteImage 的灰块语义。两套路由契约不同，别硬套。
struct ItemTitleLogoView: View {
    let item: MediaItem
    let server: (any MediaServer)?
    var maxHeight: CGFloat = 80
    var maxWidth: CGFloat = 420
    var fontSize: CGFloat = 28
    /// 紧凑布局（iPhone 详情页）把 logo/标题居中，常规布局左对齐。
    var centered: Bool = false
    /// 文本兜底色跟随外观（日间深字 / 夜间白字）。氛围布局没有压暗带兜底时开；
    /// 老横幅恒在暗色图上，保持白字默认。
    var adaptiveText: Bool = false
    /// 外部已解析好的标题 Logo 取图目标（兼容服务端 logo 与 TMDB ClearLogo）。
    /// nil = 按 `item.logoImageTag` + `item.imageTarget(server, kind: .logo, ...)` 的既有逻辑。
    var resolvedTarget: (url: URL?, authHeader: String?, cacheScope: String?)? = nil
    /// 兜底文本标题与 accessibilityLabel（TMDB 补全后的展示名）。nil = `item.name`。
    var displayTitle: String? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var logoImage: PlatformImage?
    @State private var loadFailed = false
    @State private var loadedKey: String?

    init(
        item: MediaItem,
        server: (any MediaServer)?,
        maxHeight: CGFloat = 80,
        maxWidth: CGFloat = 420,
        fontSize: CGFloat = 28,
        centered: Bool = false,
        adaptiveText: Bool = false,
        resolvedTarget: (url: URL?, authHeader: String?, cacheScope: String?)? = nil,
        displayTitle: String? = nil
    ) {
        self.item = item
        self.server = server
        self.maxHeight = maxHeight
        self.maxWidth = maxWidth
        self.fontSize = fontSize
        self.centered = centered
        self.adaptiveText = adaptiveText
        self.resolvedTarget = resolvedTarget
        self.displayTitle = displayTitle

        // 同步从内存缓存中探测：若已有位图缓存，首帧直接上图，0 毫秒闪烁。
        // 用外部解析好的目标（TMDB ClearLogo 或服务端 logo）而非只看 item.logoImageTag：
        // 未入库电影没有服务端 logo tag，但缓存里可能已经有 TMDB 的那张。
        let maxPixel = Int(max(maxWidth, maxHeight) * 2)
        let target = Self.logoTarget(item: item, server: server,
                                     resolvedTarget: resolvedTarget, maxPixel: maxPixel)
        if let url = target.url,
           let cached = ImagePipeline.shared.memoryCachedImage(
               url: url,
               authHeader: target.authHeader,
               cacheScope: target.cacheScope,
               maxPixelSize: maxPixel
           ) {
            _logoImage = State(initialValue: cached)
            _loadedKey = State(initialValue: Self.loadKey(itemID: item.id, target: target))
        }
    }

    /// 实际生效的 Logo 取图目标。`resolvedTarget` 有值时一律以它为准（它已经包含了
    /// 服务端 logo 与 TMDB ClearLogo 的合并结果）；未传时维持原有的服务端取图链。
    private static func logoTarget(
        item: MediaItem,
        server: (any MediaServer)?,
        resolvedTarget: (url: URL?, authHeader: String?, cacheScope: String?)?,
        maxPixel: Int
    ) -> (url: URL?, authHeader: String?, cacheScope: String?) {
        if let resolvedTarget { return resolvedTarget }
        guard item.logoImageTag != nil else { return (nil, nil, nil) }
        let target = item.imageTarget(server, kind: .logo, width: maxPixel)
        return (target.url, target.authHeader, server?.profile.imageCacheScope)
    }

    private static func loadKey(
        itemID: String,
        target: (url: URL?, authHeader: String?, cacheScope: String?)
    ) -> String {
        "\(itemID)#\(target.url?.absoluteString ?? "")#\(target.cacheScope ?? "")"
    }

    var body: some View {
        let maxPixel = Int(max(maxWidth, maxHeight) * 2)
        let target = Self.logoTarget(item: item, server: server,
                                     resolvedTarget: resolvedTarget, maxPixel: maxPixel)
        let effectiveURL = target.url
        let title = displayTitle ?? item.name
        Group {
            if let logoImage {
                Image(platform: logoImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: maxWidth, maxHeight: maxHeight, alignment: centered ? .center : .leading)
                    .shadow(color: .black.opacity(0.6), radius: 4, y: 2)
                    .accessibilityLabel(title)
                    .transition(.section)
            } else if effectiveURL != nil && !loadFailed {
                // 已知有 Logo 且正在加载中（来自磁盘或网络）：展示骨架占位，避免先闪出文字标题
                SkeletonBlock(cornerRadius: 4)
                    .frame(width: min(maxWidth * 0.55, 180), height: min(maxHeight * 0.55, 28))
                    .skeletonShimmer()
                    .transition(.section)
            } else {
                // 未配置 Logo 或加载失败：展示标准文本标题
                Text(title)
                    .font(.system(size: fontSize, weight: .bold))
                    .foregroundStyle(adaptiveText && colorScheme == .light ? Color.primary : .white)
                    .lineLimit(2)
                    .shadow(color: .black.opacity(0.5), radius: 4)
                    .transition(.section)
            }
        }
        .motion(Motion.standard, value: logoImage != nil)
        .task(id: Self.loadKey(itemID: item.id, target: target)) {
            let key = Self.loadKey(itemID: item.id, target: target)
            guard let url = effectiveURL else {
                logoImage = nil
                loadFailed = false
                loadedKey = key
                return
            }
            if loadedKey == key, logoImage != nil {
                return
            }
            if let cached = ImagePipeline.shared.memoryCachedImage(url: url, authHeader: target.authHeader, cacheScope: target.cacheScope, maxPixelSize: maxPixel) {
                logoImage = cached
                loadFailed = false
                loadedKey = key
                return
            }
            let maxRecoveryRetries = 3
            var recoveryRetries = 0
            while !Task.isCancelled {
                let epochBeforeLoad = ImagePipeline.shared.hostRecoveryEpoch(for: url)
                do {
                    if let loaded = try await ImagePipeline.shared.load(url, authHeader: target.authHeader, cacheScope: target.cacheScope, maxPixelSize: maxPixel) {
                        guard !Task.isCancelled else { return }
                        logoImage = loaded
                        loadFailed = false
                        loadedKey = key
                        return
                    } else {
                        loadFailed = true
                        loadedKey = key
                        return
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    loadFailed = true
                    loadedKey = key
                    guard recoveryRetries < maxRecoveryRetries else { return }
                    recoveryRetries += 1
                    let recovered = await ImagePipeline.shared.waitForHostRecovery(
                        for: url, after: epochBeforeLoad)
                    guard recovered, !Task.isCancelled else { return }
                }
            }
        }
    }
}

// MARK: - 卡片

/// 海报卡（最近添加 / 媒体库网格）：图区（**比例跟随图片**）+ 标题区 + 年份。
///
/// **卡宽两档语义**（`width`，与 `MediaArtwork.width` 同口径）：
/// - **给定值**＝定宽卡（Rail、常规宽度网格），宽度写死、超长标题撑不宽它；
///   标题与年份同一行、左对齐。
/// - **nil**＝跟随所在网格的**列宽**（紧凑端海报墙，见 `PosterGrid`）；此时标题区
///   换成**两行居中**（标题一行、年份一行）。手机上单卡只有 110pt 出头，标题和
///   年份挤一行会双双被截断——Rex 的媒体库也是这个版式（截图像素实测：标题
///   与所在卡左右居中对齐、年份在其下一行更小更淡）。
///
/// 注意这个 `nil` 以前是「回落 178pt 定宽」：紧凑网格传 nil 本意是跟随列宽，
/// 实际却按 178 画，比列宽还宽 6pt，卡片两侧各溢出 3pt（卡缝从 14pt 缩成 8pt）。
/// 语义改成跟随列宽后，Rail 那几处必须显式给宽度（那正是「定宽卡」的意思）。
struct PosterCard: View {
    let item: MediaItem
    let server: (any MediaServer)?
    var width: CGFloat? = Metrics.posterWidth
    /// 封面覆盖：条目自身没有服务端图时外部补一张（当前唯一来源是**合集的 TMDB 海报**）。
    /// nil = 用条目自己的图（`imageTarget` 那条既有链）。
    ///
    /// 为什么要开这个口子：合集在服务端**本来就没有图**（实测 `ImageTags: {}`），
    /// 卡片只剩占位图标；而 TMDB 合集的海报要经一次解析才有（见
    /// `AppModel.collectionPosterURL`）。把「取哪张图」留给调用方，卡片本身不必知道
    /// TMDB 的存在。
    var posterOverride: URL? = nil

    var onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.imageCacheScope) private var environmentCacheScope
    @State private var hovering = false

    private var effectiveCacheScope: String? {
        server?.profile.imageCacheScope ?? environmentCacheScope
    }

    /// 跟随列宽＝紧凑海报墙版式（两行居中标题区），见类型注释。
    private var fillsColumn: Bool { width == nil }

    var body: some View {
        return Button(action: onTap) {
            VStack(alignment: fillsColumn ? .center : .leading, spacing: fillsColumn ? 6 : 9) {
                let serverTarget = item.imageTarget(server, kind: .primary, width: 400)
                // 覆盖图优先，但它**免鉴权**（TMDB CDN 不校验）：带上服务端凭证
                // 既无意义、也把凭证多送一处。
                let url = posterOverride ?? serverTarget.url
                let isFileLibraryCard = posterOverride == nil && (server == nil || FileLibraryArtwork.isFileLibraryTag(item.primaryImageTag))
                MediaArtwork(
                    url: url,
                    authHeader: posterOverride == nil ? serverTarget.authHeader : nil,
                    cacheScope: posterOverride == nil ? effectiveCacheScope : nil,
                    shape: .poster,
                    width: width,
                    // 解码预算不写死：按卡片实际显示尺寸 × 屏幕缩放算（见 MediaArtwork）。
                    // 合集在服务端不带图是常态（新建的合集默认没有封面），
                    // 给它一个「一叠海报」的图标，别显示成一张破图。
                    emptyIcon: item.kind == .boxSet ? "rectangle.stack.fill" : "photo",
                    // 本地文件媒体库的海报来自 TMDB，番剧（~0.707）与电影（0.667）比例略有差异；
                    // 统一锁定与骨架一致的 `Metrics.posterFallbackRatio`（0.70）并采用 `.fill` 轻微放大铺满裁切，
                    // 既保证满屏海报无灰边、不留缝，也让所有已匹配/未匹配卡片高度完全对齐。
                    // Jellyfin / Emby 维持服务端 `PrimaryImageAspectRatio` 的原样逻辑。
                    aspectRatio: isFileLibraryCard ? Metrics.posterFallbackRatio : item.primaryImageAspectRatio.map { CGFloat($0) },
                    scaling: isFileLibraryCard ? .fill : nil
                )
                .opacity(item.playable ? 1 : 0.48)
                .overlay(alignment: .bottomTrailing) {
                    if !item.playable {
                        Text("不可用")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.72), in: Capsule())
                            .padding(6)
                    }
                }
                if fillsColumn {
                    columnMeta
                } else {
                    inlineMeta
                }
            }
            // 定宽卡锁住宽度（超长标题不许把卡撑得比海报还宽）；跟随列宽时不锁，
            // 卡自己吃满网格列（图区把列宽接过来，标题区再按它居中）。
            .frame(width: width)
        }
        .buttonStyle(.plain)
        .hoverLift(active: hovering, reduceMotion: reduceMotion)
        .onHover { hovering = $0 }
    }

    /// 紧凑海报墙（跟随列宽）的标题区：标题一行、年份一行，整体居中。
    /// 标题独占一行才装得下 Rex 那种 7–8 字的剧名（`lineLimit(1)` 超出截尾）。
    private var columnMeta: some View {
        VStack(spacing: 2) {
            Text(item.name)
                .font(.footnote)
                .lineLimit(1)
                .foregroundStyle(.primary)
            if let year = item.year {
                Text(String(year))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Rail / 常规宽度网格的标题区：标题左、年份右，同一行（原样）。
    private var inlineMeta: some View {
        HStack {
            Text(item.name)
                .lineLimit(1)
                .foregroundStyle(.primary)
            Spacer(minLength: 4)
            if let year = item.year {
                Text(String(year))
                    .monospacedDigit()
                    .layoutPriority(1)
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.footnote)
    }
}

/// 首页「最近添加」卡：**16:9 横版**图 + 标题 + 「年份 · 类型」两行文案，定宽。
///
/// 版式照 Rex 的首页「最近更新」定（2026-10-11 对照截图实测），与 `PosterCard`
/// （2:3 海报）的差别有两处：
/// - **画幅**：那一栏是 16:9 横版，卡宽 ≈ 屏宽的 41%，同屏「继续观看」的剧照卡是
///   59%——参考产品的口径就是「最近添加比剧照卡小一档」，而本 App 原先这一栏
///   用的是 2:3 海报（紧凑 120 宽 / 180 高，面积是 Rex 那张的两倍多）。
/// - **取图链**：走 `homeStillImageChoice`（Thumb → Backdrop → Primary），与
///   「继续观看」同一条链，所以条目有横版图时不会被裁；没有横版图才落到 Primary
///   海报、由 `.fill` 裁出中间一段（剧照画幅刻意不跟随图片比例，理由见
///   `MediaArtwork.Shape.followsImageRatio`）。
///
/// 文案两行：标题一行、「年份 · 类型」一行（Rex 是 `2024 · 喜剧`）。两样都缺时
/// 第二行整行不画，不留空行。
struct LatestCard: View {
    let item: MediaItem
    let server: (any MediaServer)?
    var width: CGFloat = Metrics.latestWidth
    var onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.imageCacheScope) private var environmentCacheScope
    @State private var hovering = false

    private var effectiveCacheScope: String? {
        server?.profile.imageCacheScope ?? environmentCacheScope
    }

    /// 「年份 · 首类型」。Jellyfin 的 `Genres` 是数组，首项就是主类型。
    private var metaLine: String? {
        var parts: [String] = []
        if let year = item.year {
            parts.append(String(year))
        }
        if let genre = item.genres.first, !genre.isEmpty {
            parts.append(genre)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 0) {
                let target = item.homeStillImageTarget(server, width: 720)
                MediaArtwork(
                    url: target.url,
                    authHeader: target.authHeader,
                    cacheScope: effectiveCacheScope,
                    shape: .still,
                    width: width
                )
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                    if let metaLine {
                        Text(metaLine)
                            .font(.footnote)
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 10)
            }
            .frame(width: width)
        }
        .buttonStyle(.plain)
        .hoverLift(active: hovering, reduceMotion: reduceMotion)
        .onHover { hovering = $0 }
    }
}

/// 媒体库类型的中文名。
extension MediaLibrary.CollectionType {
    var displayName: String {
        switch self {
        case .movies: "电影"
        case .tvshows: "剧集"
        case .music: "音乐"
        case .musicvideos: "MV"
        case .homevideos: "家庭视频"
        case .boxsets: "合集"
        case .books: "书籍"
        case .photos: "照片"
        case .playlists: "播放列表"
        case .livetv: "直播电视"
        case .folders, .unknown: "混合内容"
        }
    }
}

/// 媒体库卡（首页媒体库栏）：16:9 库封面 + 标题行 + 类型副标题。
/// 布局对齐 `StillCard`（封面取 Jellyfin/Emby UserView 自己的 Primary 图，
/// 带 tag 供缓存失效），Rail 走 `.still` 档高度。
///
/// 服务端**没给库封面**时（合集库是必然：实测 7 种图片类型全部 404）用 `collageURLs`
/// 里的内容海报拼一张 2×2；拼不出来才落回占位图标。
struct LibraryCard: View {
    let library: MediaLibrary
    let server: (any MediaServer)?
    /// 内容海报（最多 4 张）：服务端没给库封面时用它拼图，见
    /// `AppModel.libraryCoverURLs(for:)`。
    var collageURLs: [URL] = []
    var width: CGFloat = Metrics.stillWidth
    var onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.imageCacheScope) private var environmentCacheScope
    @State private var hovering = false

    private var effectiveCacheScope: String? {
        server?.profile.imageCacheScope ?? environmentCacheScope
    }

    private var coverTarget: (url: URL?, authHeader: String?) {
        guard let server, library.primaryImageTag != nil else { return (nil, nil) }
        let url = try? server.imageURL(
            itemID: library.id, type: .primary, maxWidth: 720, tag: library.primaryImageTag)
        return (url, server.authorizationHeader)
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 0) {
                let target = coverTarget
                if target.url == nil {
                    LibraryCoverCollage(
                        urls: Array(collageURLs.prefix(4)),
                        title: library.name,
                        authHeader: server?.authorizationHeader,
                        cacheScope: effectiveCacheScope,
                        width: width)
                } else {
                    MediaArtwork(
                        url: target.url,
                        authHeader: target.authHeader,
                        cacheScope: effectiveCacheScope,
                        shape: .still,
                        width: width,
                        // 合集库（UserView 的 CollectionType = boxsets）在服务端没有封面图
                        // ——实测 `/UserViews` 里它是 `ImageTags: {}`，以前照样拼 URL、每渲染
                        // 一次就 404 一次（跨会话在日志里反复出现），显示的却是同一张灰底。
                        emptyIcon: library.collectionType == .boxsets ? "rectangle.stack.fill" : "photo"
                    )
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(library.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                    Text(library.collectionType.displayName)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.top, 10)
            }
            .frame(width: width)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("打开媒体库 \(library.name)")
        .hoverLift(active: hovering, reduceMotion: reduceMotion)
        .onHover { hovering = $0 }
    }
}

/// 库卡封面拼图：把库里的内容海报拼成一张 16:9 的图。
///
/// 存在的理由：服务端对某些库**一张图都没有**（合集库实测 7 种图片类型全 404），
/// 而库卡空着会让人以为这个库是坏的。1 张铺满、2 张并排、3 张上二下一、4 张 2×2——
/// 每格都 `scaledToFill` + 裁切，所以任何张数都恰好填满、不留缝也不变形。
private struct LibraryCoverCollage: View {
    let urls: [URL]
    let title: String
    let authHeader: String?
    var cacheScope: String? = nil
    let width: CGFloat

    private var height: CGFloat { width * 9.0 / 16.0 }

    var body: some View {
        ZStack {
            Group {
                switch urls.count {
                case 0:
                    LinearGradient(
                        colors: [Color(white: 0.24), Color(white: 0.14)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                case 1:
                    cell(urls[0], cellWidth: width, cellHeight: height)
                case 2:
                    HStack(spacing: 0) {
                        cell(urls[0], cellWidth: width / 2, cellHeight: height)
                        cell(urls[1], cellWidth: width / 2, cellHeight: height)
                    }
                case 3:
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            cell(urls[0], cellWidth: width / 2, cellHeight: height / 2)
                            cell(urls[1], cellWidth: width / 2, cellHeight: height / 2)
                        }
                        cell(urls[2], cellWidth: width, cellHeight: height / 2)
                    }
                default:
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            cell(urls[0], cellWidth: width / 2, cellHeight: height / 2)
                            cell(urls[1], cellWidth: width / 2, cellHeight: height / 2)
                        }
                        HStack(spacing: 0) {
                            cell(urls[2], cellWidth: width / 2, cellHeight: height / 2)
                            cell(urls[3], cellWidth: width / 2, cellHeight: height / 2)
                        }
                    }
                }
            }
            .frame(width: width, height: height)

            // 暗色遮罩：压低海报拼图亮度并增强层次感，让居中的媒体库自定义名称清晰易读。
            LinearGradient(
                colors: [
                    Color.black.opacity(0.30),
                    Color.black.opacity(0.48),
                    Color.black.opacity(0.36)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            Text(title)
                .font(.system(size: max(22, min(32, width * 0.115)), weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.72)
                .shadow(color: .black.opacity(0.65), radius: 8, y: 2)
                .padding(.horizontal, 18)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: Metrics.cardRadius))
        .overlay {
            RoundedRectangle(cornerRadius: Metrics.cardRadius)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
        }
    }

    /// 一格。显式锁定格宽格高并 `.fill` 铺满裁切，防止 2×2 拼图内各张不同比例的番剧海报互相挤压或留缝。
    private func cell(_ url: URL, cellWidth: CGFloat, cellHeight: CGFloat) -> some View {
        RemoteImage(
            url: url,
            authHeader: authHeader,
            cacheScope: cacheScope,
            maxPixelSize: Int(width * 2),
            scaling: .fill
        )
        .frame(width: cellWidth, height: cellHeight)
        .clipped()
    }
}

/// 继续观看卡：16:9 剧照 + 进度点 + 进度条 + 「还剩 xx」副标题。
struct StillCard: View {
    let item: MediaItem
    let server: (any MediaServer)?
    let actionIcon: String
    let actionAccessibilityLabel: String?
    var width: CGFloat = Metrics.stillWidth
    var onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.imageCacheScope) private var environmentCacheScope
    @State private var hovering = false

    private var effectiveCacheScope: String? {
        server?.profile.imageCacheScope ?? environmentCacheScope
    }

    init(
        item: MediaItem,
        server: (any MediaServer)?,
        actionIcon: String = "play.fill",
        actionAccessibilityLabel: String? = nil,
        width: CGFloat = Metrics.stillWidth,
        onTap: @escaping () -> Void
    ) {
        self.item = item
        self.server = server
        self.actionIcon = actionIcon
        self.actionAccessibilityLabel = actionAccessibilityLabel
        self.width = width
        self.onTap = onTap
    }

    private var title: String {
        if let seriesName = item.seriesName, !seriesName.isEmpty {
            if item.name.isEmpty || item.name == seriesName || item.name.contains(seriesName) {
                return item.name.isEmpty ? seriesName : item.name
            }
            return "\(seriesName) · \(item.name)"
        }
        return item.name
    }

    private var subtitle: String {
        if let label = item.episodeLabel {
            if let remaining = remaining, remaining > 0 {
                return "\(label) · 还剩 \(RuntimeText.format(remaining))"
            }
            return label
        }
        if let remaining, remaining > 0 {
            return "还剩 \(RuntimeText.format(remaining))"
        }
        return item.seriesName ?? item.genres.prefix(2).joined(separator: " / ")
    }

    private var remaining: Double? {
        item.runtimeSeconds.map { max($0 - (item.playState?.positionSeconds ?? 0), 0) }
    }

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 0) {
                let target = item.homeStillImageTarget(server, width: 720)
                MediaArtwork(
                    url: target.url,
                    authHeader: target.authHeader,
                    cacheScope: effectiveCacheScope,
                    shape: .still,
                    width: width
                ) {
                    ZStack(alignment: .bottomLeading) {
                        // 底部只做很轻的可读性压暗；不再为常驻按钮铺厚渐变。
                        LinearGradient(
                            colors: [.black.opacity(hovering || voiceOverEnabled ? 0.45 : 0.22), .clear],
                            startPoint: .bottom,
                            endPoint: .center
                        )
                        // 整卡可点时，角标只是 affordance：悬停/VoiceOver 才出现，避免压住剧照。
                        actionBadge
                            // 略离开海报圆角与底边，避免贴边。
                            .padding(18)
                            .opacity(actionBadgeVisible ? 1 : 0)
                            .scaleEffect(actionBadgeVisible ? 1 : 0.92)
                            .motion(Motion.fast, value: actionBadgeVisible)
                            .accessibilityHidden(true)
                    }
                }

                // 进度条是海报框的一部分：紧贴框底、与框同宽，作为一条收边，不叠在图片上。
                // 中性半透明色，深浅色模式下都自然融入卡片，不抢海报的调子。
                CardProgressTrack(fraction: progress, width: width)
                    .padding(.top, 6)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.top, 10)
            }
            .frame(width: width)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(actionAccessibilityLabel ?? "播放 \(title)")
        .accessibilityValue("\(subtitle)，已播放 \(Int(progress * 100))%")
        .hoverLift(active: hovering, reduceMotion: reduceMotion)
        .onHover { hovering = $0 }
    }

    /// 悬停或读屏时显示；减弱动态效果时仍显示，避免只靠动画提示可点。
    private var actionBadgeVisible: Bool {
        hovering || voiceOverEnabled || reduceMotion
    }

    private var actionBadge: some View {
        Image(systemName: actionIcon)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .background(.ultraThinMaterial.opacity(0.92), in: Circle())
            .background(Circle().fill(.black.opacity(0.28)))
            .overlay {
                Circle().strokeBorder(.white.opacity(0.55), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
    }

    private var progress: Double {
        min(max(item.playState?.percentage ?? 0, 0), 1)
    }
}
