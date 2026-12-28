import Foundation

/// TMDB 响应模型。
///
/// 只声明**我们真的会用到**的字段：TMDB 的响应很大（`append_to_response` 之后
/// 一部剧的 payload 可达几百 KB），把不用的字段也解出来等于白白占内存与磁盘。
///
/// 解码一律**宽容**（`decodeIfPresent` + 默认值）：TMDB 的字段会增删，
/// 而解析失败意味着整条补全失败——比某个字段取到 nil 严重得多。

// MARK: - 媒体类型

/// TMDB 的实体类型。`season` / `episode` 不是顶层端点，靠父剧集 id + 季集号定位。
public enum TMDbMediaType: String, Sendable, Codable, CaseIterable {
    case movie
    case tv
    case season
    case episode
    /// TMDB 的**合集**（`/collection/{id}`）——「同一系列的多部电影」那层容器，
    /// 对应 Jellyfin / Emby 的合集（BoxSet）。**只装电影**：TMDB 没有剧集的合集概念。
    case collection

    /// 顶层详情端点路径段（季/集没有独立端点，走 `/tv/{id}/season/{n}`）。
    var endpointSegment: String? {
        switch self {
        case .movie: "movie"
        case .tv: "tv"
        case .collection: "collection"
        case .season, .episode: nil
        }
    }

    /// 搜索结果里的 `media_type` 字段（`/search/multi` 用）。
    public var searchResultKind: String {
        switch self {
        case .movie: "movie"
        case .tv: "tv"
        case .collection: "collection"
        case .season, .episode: "tv"
        }
    }
}

// MARK: - 详情

/// 一部电影 / 剧集的详情（含 `append_to_response` 带回来的关联块）。
public struct TMDbEntity: Sendable, Equatable, Codable {
    public var id: Int
    public var mediaType: TMDbMediaType
    /// 本地化标题（`title` 或 `name`）。可能为空串——那门语言没有翻译时 TMDB 就这么返回。
    public var title: String?
    /// 原始语言标题（`original_title` / `original_name`）。**永远非空**，是最后兜底。
    public var originalTitle: String?
    /// 上映 / 首播日期（`release_date` / `first_air_date`，格式 `yyyy-MM-dd`）。
    /// Optional 兼容旧缓存。
    public var releaseDate: String?
    public var overview: String?
    public var posterPath: String?
    /// TMDB `images.posters` 中精选的无字竖版海报（`iso_639_1 == null`）。
    /// 供手机端全屏竖版详情页使用，避免海报自带标题与 ClearLogo 重叠；老缓存解码为 nil。
    public var textlessPosterPath: String?
    /// 标题 ClearLogo（TMDB `images.logos`）的 `file_path` 列表（已按语言与评分排序，过滤 `.svg`）。
    ///
    /// 与 `backdropPaths` 同语义：老缓存解码为 `nil`（触发一次补拉），拉过但 TMDB 无 logo 时为 `[]`。
    public var logoPaths: [String]?
    public var backdropPath: String?
    /// 剧照（TMDB `images.backdrops`）的 `file_path` 列表，已按推荐顺序排好。
    ///
    /// **Optional 是有意的**：老缓存里没有这个键，解出来是 nil——它表示「这份缓存
    /// 还没带剧照数据」，走刷新时据此补拉一次。拉过但 TMDB 没有剧照时是 `[]`，
    /// 不能再把它当旧缓存反复回源，所以「没有剧照」与「没拉过」必须是两个值。
    public var backdropPaths: [String]?
    public var voteAverage: Double?
    public var genres: [String]
    public var cast: [CastMember]
    /// 剧集的季列表。
    public var seasons: [SeasonSummary]
    public var originalLanguage: String?
    public var imdbID: String?
    /// 内容分级（按 `language` 取一条，用于和 Jellyfin 的 officialRating 对齐）。
    public var contentRating: String?

    /// 这部电影**属于哪个 TMDB 合集**（电影详情里的 `belongs_to_collection.id`）。
    ///
    /// 这是把服务端的「合集」对到 TMDB 合集的**权威入口**：合集自己没有可用的
    /// `ProviderIds["Tmdb"]`（实测 Jellyfin 手工建的合集是空 Map），但它的成员电影
    /// 每一条都写着归属于哪个合集。见 `TMDbEnricher.refreshCollection`。
    ///
    /// **Optional 是有意的**：老缓存里没有这个键，`decodeIfPresent` 解成 nil
    /// （「这份数据没带这条信息」），不会因为加字段而让既有 payload 全部解不出来。
    public var collectionID: Int?

    /// TMDB 合集里的电影（`/collection/{id}` 响应的 `parts`）。
    ///
    /// 合集详情才有；电影/剧集的响应没有这个键。和 `collectionID` 一样必须是
    /// Optional：老缓存里的 entity payload 没有 `parts`，非 Optional 会让整条
    /// 补全数据解不出来（等同于一次升级清空全部 TMDB 缓存）。
    ///
    /// 每项只带**列表展示与本地映射所需**的字段：本地片库里同一部电影是哪一个
    /// `MediaItem` 不靠标题猜，而由 `tmdb_link` 的 `movie/{id}` 对应反查。
    public var parts: [TMDbCollectionPart]?

    public init(
        id: Int,
        mediaType: TMDbMediaType,
        title: String? = nil,
        originalTitle: String? = nil,
        releaseDate: String? = nil,
        overview: String? = nil,
        posterPath: String? = nil,
        textlessPosterPath: String? = nil,
        logoPaths: [String]? = [],
        backdropPath: String? = nil,
        backdropPaths: [String]? = nil,
        voteAverage: Double? = nil,
        genres: [String] = [],
        cast: [CastMember] = [],
        seasons: [SeasonSummary] = [],
        originalLanguage: String? = nil,
        imdbID: String? = nil,
        contentRating: String? = nil,
        collectionID: Int? = nil,
        parts: [TMDbCollectionPart] = []
    ) {
        self.id = id
        self.mediaType = mediaType
        self.title = title
        self.originalTitle = originalTitle
        self.releaseDate = releaseDate
        self.overview = overview
        self.posterPath = posterPath
        self.textlessPosterPath = textlessPosterPath
        self.logoPaths = logoPaths
        self.backdropPath = backdropPath
        self.backdropPaths = backdropPaths
        self.voteAverage = voteAverage
        self.genres = genres
        self.cast = cast
        self.seasons = seasons
        self.originalLanguage = originalLanguage
        self.imdbID = imdbID
        self.contentRating = contentRating
        self.collectionID = collectionID
        self.parts = parts
    }

    /// 便捷读取首选 ClearLogo 路径。
    public var logoPath: String? { logoPaths?.first }

    /// 上映 / 首播年份（`releaseDate` 前四位）。
    public var year: Int? {
        guard let releaseDate, releaseDate.count >= 4 else { return nil }
        return Int(releaseDate.prefix(4))
    }

    /// 有没有「值得展示」的内容——补全后拿它判断是否落库。
    public var hasDisplayableContent: Bool {
        let hasTitle = !(title ?? "").isEmpty
        let hasOverview = !(overview ?? "").isEmpty
        return hasTitle || hasOverview || posterPath != nil || textlessPosterPath != nil || logoPath != nil || backdropPath != nil
    }
}

/// TMDB 合集里的一部电影（`/collection/{id}` 的 `parts` 项）。
///
/// 字段全部宽容可选：TMDB 的 `parts` 在不同语言 / 旧片下可能缺海报、简介或
/// 上映日期。缺字段只影响这一张卡片的展示，不能让整份合集数据解码失败。
public struct TMDbCollectionPart: Sendable, Equatable, Codable {
    public var id: Int
    public var title: String?
    public var originalTitle: String?
    public var overview: String?
    public var posterPath: String?
    public var backdropPath: String?
    public var releaseDate: String?
    public var voteAverage: Double?

    public init(
        id: Int,
        title: String? = nil,
        originalTitle: String? = nil,
        overview: String? = nil,
        posterPath: String? = nil,
        backdropPath: String? = nil,
        releaseDate: String? = nil,
        voteAverage: Double? = nil
    ) {
        self.id = id
        self.title = title
        self.originalTitle = originalTitle
        self.overview = overview
        self.posterPath = posterPath
        self.backdropPath = backdropPath
        self.releaseDate = releaseDate
        self.voteAverage = voteAverage
    }

    /// 上映年份（`release_date` 前四位）。
    ///
    /// 只用于排序 / 展示，不参与等价判断；日期非法时返回 nil。
    public var year: Int? {
        guard let releaseDate, releaseDate.count >= 4 else { return nil }
        return Int(releaseDate.prefix(4))
    }
}

public struct CastMember: Sendable, Equatable, Codable {
    public var id: Int
    public var name: String
    public var character: String?
    public var profilePath: String?

    public init(id: Int, name: String, character: String? = nil, profilePath: String? = nil) {
        self.id = id
        self.name = name
        self.character = character
        self.profilePath = profilePath
    }
}

/// 剧集详情里的季摘要。
public struct SeasonSummary: Sendable, Equatable, Codable {
    public var seasonNumber: Int
    public var name: String?
    public var overview: String?
    public var posterPath: String?
    public var episodeCount: Int?

    public init(seasonNumber: Int, name: String? = nil, overview: String? = nil,
                posterPath: String? = nil, episodeCount: Int? = nil) {
        self.seasonNumber = seasonNumber
        self.name = name
        self.overview = overview
        self.posterPath = posterPath
        self.episodeCount = episodeCount
    }
}

/// 一季的全部集（`/tv/{id}/season/{n}`）——**一次请求拿一整季**，
/// 不是每集一次。这是控制配额的关键（见 `TMDbClient.season`）。
public struct TMDbSeason: Sendable, Equatable, Codable {
    public var seasonNumber: Int
    public var name: String?
    public var overview: String?
    public var posterPath: String?
    public var episodes: [EpisodeEntry]

    public init(seasonNumber: Int, name: String? = nil, overview: String? = nil,
                posterPath: String? = nil, episodes: [EpisodeEntry] = []) {
        self.seasonNumber = seasonNumber
        self.name = name
        self.overview = overview
        self.posterPath = posterPath
        self.episodes = episodes
    }
}

public struct EpisodeEntry: Sendable, Equatable, Codable {
    public var episodeNumber: Int
    public var name: String?
    public var overview: String?
    public var stillPath: String?
    public var airDate: String?
    public var runtime: Int?
    public var voteAverage: Double?

    public init(episodeNumber: Int, name: String? = nil, overview: String? = nil,
                stillPath: String? = nil, airDate: String? = nil, runtime: Int? = nil,
                voteAverage: Double? = nil) {
        self.episodeNumber = episodeNumber
        self.name = name
        self.overview = overview
        self.stillPath = stillPath
        self.airDate = airDate
        self.runtime = runtime
        self.voteAverage = voteAverage
    }
}

public extension TMDbSeason {
    /// 在播判据的季终宽限（天）：最后一集播出后 N 天内，季仍按「在播」处理。
    ///
    /// 不给宽限的话，「还有未播集」一过季终日整季就被判定型、回归常规缓存期，
    /// 而季终集的集名/翻译往往要滞后几天才补（TMDB 侧实测播出后数小时到一天，
    /// 滞后的翻译更常见）——季终集恰好是最想让用户看到真名的一集。
    static let airingGraceDays = 7

    /// 是否「在播 / 还在变」。
    ///
    /// 三档，从宽到严：
    /// - 空季（数据还没进）或存在**未定档**（`airDate == nil`）或**解析不出**的集
    ///   → 在播。未知 ≠ 已播，保守按还要刷处理（与 `TMDbAirDate`「解析不出一律
    ///   nil」的口径衔接）。
    /// - 存在未播出集（播出日 ≥ 今天）→ 在播。播出日**恰为今天**算未播（当晚才播）。
    /// - 季终宽限：最后一集播出后 `airingGraceDays` 天内 → 仍算在播（见上）。
    ///
    /// 全部集已定档、已播出且超出宽限 → 定型，回归常规缓存期。
    ///
    /// 日期一律走 `TMDbAirDate.parse`（本地时区、共享 parser），**不做字符串字典序
    /// 比较**——坏日期（「2026-13-45」）字典序下会按任意方向误判成未来/过去。
    var isAiring: Bool {
        if let rust = RustTMDbEnricher.make(),
           let airing = try? rust.policy("airing",cache:.init(season:self)) { return airing }
        return nativeIsAiring()
    }

    func nativeIsAiring(now: Date = Date()) -> Bool {
        if episodes.isEmpty { return true }
        if episodes.contains(where: { episode in
            guard let air = TMDbAirDate.parse(episode.airDate) else { return true }
            return air >= Self.startOfToday(now)
        }) { return true }
        if let last = episodes.compactMap({ TMDbAirDate.parse($0.airDate) }).max(),
           now.timeIntervalSince(last) < TimeInterval(Self.airingGraceDays * 24 * 60 * 60) {
            return true
        }
        return false
    }

    /// 本地时区的当日零点（`TMDbAirDate.parse` 就是本地时区口径，比较必须对齐）。
    private static func startOfToday(_ date: Date) -> Date {
        Calendar.current.startOfDay(for: date)
    }
}

// MARK: - 搜索结果

/// 标题搜索结果的一项。用于没有 `ProviderIds["Tmdb"]` 时的兜底匹配。
public struct TMDbSearchResult: Sendable, Equatable, Codable {
    public var id: Int
    public var mediaType: TMDbMediaType
    public var title: String?
    public var originalTitle: String?
    public var overview: String?
    public var posterPath: String?
    /// 发行年 / 首播年（电影 `release_date`、剧集 `first_air_date`）。
    public var year: Int?
    public var popularity: Double?

    public init(id: Int, mediaType: TMDbMediaType, title: String? = nil,
                originalTitle: String? = nil, overview: String? = nil,
                posterPath: String? = nil, year: Int? = nil, popularity: Double? = nil) {
        self.id = id
        self.mediaType = mediaType
        self.title = title
        self.originalTitle = originalTitle
        self.overview = overview
        self.posterPath = posterPath
        self.year = year
        self.popularity = popularity
    }
}

// MARK: - 图片尺寸

/// TMDB 的图片 CDN 只认固定尺寸档，不接受任意宽度。
///
/// 我们的调用点传的是「希望的最大宽度」（如 400 / 720 / 1600），必须映射到最近的档位：
/// 取**不小于**请求宽度的最小档（宁可略大也别糊），超出最大档时用 `original`。
public enum TMDbImageSize: String, Sendable, CaseIterable {
    case w92, w154, w185, w342, w500, w780, w1280
    case original

    var width: Int? {
        switch self {
        case .w92: 92
        case .w154: 154
        case .w185: 185
        case .w342: 342
        case .w500: 500
        case .w780: 780
        case .w1280: 1280
        case .original: nil
        }
    }

    /// TMDB `/configuration` 声明的竖版海报档位（不含仅适用于 backdrop 的 `w1280`）。
    private static let posterSizedCases: [TMDbImageSize] = [.w92, .w154, .w185, .w342, .w500, .w780]

    /// TMDB `/configuration` 声明的 ClearLogo 档位（`w45` 略过，超过 `w500` 直接取原图）。
    private static let logoSizedCases: [TMDbImageSize] = [.w92, .w154, .w185, .w500]

    static func nearest(to width: Int) -> TMDbImageSize {
        nearest(to: width, from: allCases.filter { $0 != .original })
    }

    static func nearestPoster(to width: Int) -> TMDbImageSize {
        nearest(to: width, from: posterSizedCases)
    }

    static func nearestLogo(to width: Int) -> TMDbImageSize {
        nearest(to: width, from: logoSizedCases)
    }

    private static func nearest(to width: Int, from candidates: [TMDbImageSize]) -> TMDbImageSize {
        guard let best = candidates
            .compactMap({ size -> (TMDbImageSize, Int)? in size.width.map { (size, $0) } })
            .filter({ $0.1 >= width })
            .min(by: { $0.1 < $1.1 })
            .map(\.0)
        else { return .original }   // 比最大档还大 → 原图
        return best
    }

    /// 拼出可直接下载的图片 URL。`path` 是 TMDB 返回的 `/xxxx.jpg`。
    ///
    /// **免鉴权**：图片 CDN 不需要 key，也不带我们的 Authorization 头
    /// （所以 `RemoteImage` 调用时 `authHeader` 传 nil）。
    ///
    /// **图片根来自设置（镜像源）**：`TMDbEndpointSettings` 每次现读键，改完即时生效；
    /// 用例要钉镜像时用 `url(path:size:endpoints:)` 显式注入，不碰全局键。
    public static func url(path: String?, size: TMDbImageSize) -> URL? {
        url(path: path, size: size, endpoints: TMDbEndpointSettings().endpoints)
    }

    /// 显式端点版本（包内用例 / 需要固定端点的调用方）。
    public static func url(path: String?, size: TMDbImageSize, endpoints: TMDbEndpoints) -> URL? {
        endpoints.imageURL(path: path, size: size)
    }

    /// 按请求宽度直接拼 URL 的便捷入口。
    public static func url(path: String?, requestedWidth: Int) -> URL? {
        url(path: path, size: nearest(to: requestedWidth))
    }

    /// 按请求宽度与已缓存端点直接拼 URL（避免在高频视图渲染路径重复读取 UserDefaults）。
    public static func url(path: String?, requestedWidth: Int, endpoints: TMDbEndpoints) -> URL? {
        url(path: path, size: nearest(to: requestedWidth), endpoints: endpoints)
    }
}
