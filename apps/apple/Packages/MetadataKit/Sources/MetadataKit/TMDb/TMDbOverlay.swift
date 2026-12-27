import CoreModel
import Foundation

/// 叠加到条目上的 TMDB 数据（**只读**，不修改服务端返回的 `MediaItem`）。
///
/// ## 为什么是独立结构而不是改写 `MediaItem`
///
/// 服务端数据与 TMDB 数据是**两个来源、两套生命周期**：
/// - 服务端数据每次刷新都会重新拉到，是「当前事实」；
/// - TMDB 数据是按用户开关叠加的**增强**，可以随时整体关掉（用户清缓存、
///   换语言、TMDB 挂了）。
///
/// 若把 TMDB 字段直接写进 `MediaItem`，这两个来源就混成一个：关掉 TMDB 后要「把
/// 之前改过的字段改回去」，而那时已经不知道原值是什么了。独立结构让「关掉」等于
/// 「不再叠加」，天然可逆。视图侧用 `DisplayMetadata` 取值，取不到就回落到
/// 服务端那套——那条路径本来就在。
///
/// 另一个附带好处：`MediaItem` 每加一个 TMDB 字段都要跟着动 Codable 与快照，
/// 而这里可以独立演进。
public struct TMDbOverlay: Sendable, Equatable {

    /// 从哪来（诊断与「数据来源」展示）。
    public var source: TMDbLinkSource
    public var confidence: Double
    public var entityKey: TMDbEntityKey

    /// 展示文本。nil = TMDB 没这条数据（不是「空字符串」——那样会顶掉服务端的值）。
    public var title: String?
    public var originalTitle: String?
    public var releaseDate: String?
    public var overview: String?
    public var genres: [String]
    public var communityRating: Double?
    public var contentRating: String?
    public var cast: [CastMember]
    /// 剧集的季列表（只有剧集级 overlay 有；电影/季/合集为空）。
    public var seasons: [SeasonSummary]
    public var imdbID: String?

    /// 图片**路径**（TMDB 的 `/xxx.jpg`）。取 URL 时按目标宽度映射档位。
    public var posterPath: String?
    /// 无字竖版海报路径（手机端全屏竖版详情头图优先使用）。
    public var textlessPosterPath: String?
    public var backdropPath: String?
    /// 剧照列表（TMDB `images.backdrops` 的 file_path，已排序）。空 = 没有剧照。
    public var backdropPaths: [String]
    /// 标题 ClearLogo 路径（TMDB `images.logos` 里选出的最佳栅格 logo）。
    public var logoPath: String?

    /// 该季的各集（**只有季叠加层才有**；电影/剧为空）。
    ///
    /// 一次请求就带回整季（见 `TMDbClient.season`），所以这里是现成的——
    /// 分集卡片能用上每集的**标题**与**简介**，正好补服务端那种「第 9 集」的占位名。
    public var episodes: [EpisodeEntry] {
        didSet {
            episodesByNumber = Self.indexEpisodes(episodes)
            cachedEpisodeCandidates = Self.makeEpisodeCandidates(episodes)
        }
    }

    /// 集号 → 分集数据的 O(1) 索引（首次出现优先，与原 `episodes.first { ... }` 语义一致）。
    /// 长番一季 200–1000 集时，选集视图每帧会按集号查标题/简介/剧照；无索引会导致 O(N×M) 扫描。
    private var episodesByNumber: [Int: EpisodeEntry]

    /// 预构建的占位候选缓存：构造 `TMDbOverlay` 时（通常在 `TMDbEnricher` 后台 actor）一次算完，
    /// 避免 `@MainActor` 每次 `rebuildEpisodeSlots()` 重扫整季并重复解析 `airDate`。
    internal var cachedEpisodeCandidates: [EpisodeCandidate]

    /// 数据抓取时间（文案「数据更新于 X 前」用）。
    public var fetchedAt: Date
    /// 是否已过缓存期（展示仍可用，只是提示可能要更新）。
    public var isExpired: Bool

    /// 电影所属的 TMDB 合集 id（`belongs_to_collection.id`）。nil = 不属于合集。
    ///
    /// 电影详情页靠它找到「同一系列的其他电影」：先读这个 id 对应的合集 overlay，
    /// 再把其中的 `collectionParts` 反查成本地片库里的 `MediaItem`。
    public var collectionID: Int?

    /// TMDB 合集里的电影列表（只有合集 overlay 有；电影/剧集/季为空）。
    public var collectionParts: [TMDbCollectionPart]

    public init(
        source: TMDbLinkSource,
        confidence: Double,
        entityKey: TMDbEntityKey,
        title: String? = nil,
        originalTitle: String? = nil,
        releaseDate: String? = nil,
        overview: String? = nil,
        genres: [String] = [],
        communityRating: Double? = nil,
        contentRating: String? = nil,
        cast: [CastMember] = [],
        seasons: [SeasonSummary] = [],
        imdbID: String? = nil,
        posterPath: String? = nil,
        textlessPosterPath: String? = nil,
        backdropPath: String? = nil,
        backdropPaths: [String] = [],
        logoPath: String? = nil,
        episodes: [EpisodeEntry] = [],
        fetchedAt: Date = Date(),
        isExpired: Bool = false,
        collectionID: Int? = nil,
        collectionParts: [TMDbCollectionPart] = []
    ) {
        self.source = source
        self.confidence = confidence
        self.entityKey = entityKey
        self.title = title
        self.originalTitle = originalTitle
        self.releaseDate = releaseDate
        self.overview = overview
        self.genres = genres
        self.communityRating = communityRating
        self.contentRating = contentRating
        self.cast = cast
        self.seasons = seasons
        self.imdbID = imdbID
        self.posterPath = posterPath
        self.textlessPosterPath = textlessPosterPath
        self.backdropPath = backdropPath
        self.backdropPaths = backdropPaths
        self.logoPath = logoPath
        self.episodes = episodes
        self.episodesByNumber = Self.indexEpisodes(episodes)
        self.cachedEpisodeCandidates = Self.makeEpisodeCandidates(episodes)
        self.fetchedAt = fetchedAt
        self.isExpired = isExpired
        self.collectionID = collectionID
        self.collectionParts = collectionParts
    }

    /// 上映 / 首播年份（`releaseDate` 前四位）。
    public var year: Int? {
        guard let releaseDate, releaseDate.count >= 4 else { return nil }
        return Int(releaseDate.prefix(4))
    }

    /// 从一份实体数据构造。
    ///
    /// - Parameter replaceText: 文本是否允许**顶替**服务端的值（用户开关）。
    ///   false 时只填服务端**缺**的字段。
    init(entity: TMDbEntity, link: TMDbLink, fetchedAt: Date, isExpired: Bool) {
        self.source = link.source
        self.confidence = link.confidence
        self.entityKey = link.entityKey
        self.title = entity.title
        self.originalTitle = entity.originalTitle
        self.releaseDate = entity.releaseDate
        self.overview = entity.overview
        self.genres = entity.genres
        self.communityRating = entity.voteAverage
        self.contentRating = entity.contentRating
        self.cast = entity.cast
        self.seasons = entity.seasons
        self.imdbID = entity.imdbID
        self.posterPath = entity.posterPath
        self.textlessPosterPath = entity.textlessPosterPath
        self.backdropPath = entity.backdropPath
        self.backdropPaths = entity.backdropPaths ?? []
        self.logoPath = entity.logoPath
        self.episodes = []
        self.episodesByNumber = [:]
        self.cachedEpisodeCandidates = []
        self.fetchedAt = fetchedAt
        self.isExpired = isExpired
        self.collectionID = entity.collectionID
        self.collectionParts = entity.parts ?? []
    }

    /// 从一季数据构造（季只有自己的简介与海报，没有演员/评分）。
    init(season: TMDbSeason, link: TMDbLink, fetchedAt: Date, isExpired: Bool) {
        self.source = link.source
        self.confidence = link.confidence
        self.entityKey = link.entityKey
        self.title = season.name
        self.originalTitle = nil
        self.releaseDate = nil
        self.overview = season.overview
        self.genres = []
        self.communityRating = nil
        self.contentRating = nil
        self.cast = []
        self.seasons = []
        self.imdbID = nil
        self.posterPath = season.posterPath
        self.textlessPosterPath = nil
        self.backdropPath = nil
        self.backdropPaths = []
        self.logoPath = nil
        self.episodes = season.episodes
        self.episodesByNumber = Self.indexEpisodes(season.episodes)
        self.cachedEpisodeCandidates = Self.makeEpisodeCandidates(season.episodes)
        self.fetchedAt = fetchedAt
        self.isExpired = isExpired
        self.collectionID = nil
        self.collectionParts = []
    }

    // MARK: - Equatable（只比较逻辑事实字段，不重复比派生索引与候选缓存）

    public static func == (lhs: TMDbOverlay, rhs: TMDbOverlay) -> Bool {
        lhs.source == rhs.source
            && lhs.confidence == rhs.confidence
            && lhs.entityKey == rhs.entityKey
            && lhs.title == rhs.title
            && lhs.originalTitle == rhs.originalTitle
            && lhs.releaseDate == rhs.releaseDate
            && lhs.overview == rhs.overview
            && lhs.genres == rhs.genres
            && lhs.communityRating == rhs.communityRating
            && lhs.contentRating == rhs.contentRating
            && lhs.cast == rhs.cast
            && lhs.seasons == rhs.seasons
            && lhs.imdbID == rhs.imdbID
            && lhs.posterPath == rhs.posterPath
            && lhs.textlessPosterPath == rhs.textlessPosterPath
            && lhs.backdropPath == rhs.backdropPath
            && lhs.backdropPaths == rhs.backdropPaths
            && lhs.logoPath == rhs.logoPath
            && lhs.episodes == rhs.episodes
            && lhs.fetchedAt == rhs.fetchedAt
            && lhs.isExpired == rhs.isExpired
            && lhs.collectionID == rhs.collectionID
            && lhs.collectionParts == rhs.collectionParts
    }

    private static func indexEpisodes(_ episodes: [EpisodeEntry]) -> [Int: EpisodeEntry] {
        guard !episodes.isEmpty else { return [:] }
        var map: [Int: EpisodeEntry] = [:]
        map.reserveCapacity(episodes.count)
        for entry in episodes where map[entry.episodeNumber] == nil {
            map[entry.episodeNumber] = entry
        }
        return map
    }

    private static func makeEpisodeCandidates(_ episodes: [EpisodeEntry]) -> [EpisodeCandidate] {
        guard !episodes.isEmpty else { return [] }
        return episodes.map { entry in
            EpisodeCandidate(
                number: entry.episodeNumber,
                title: entry.name,
                overview: entry.overview,
                stillPath: entry.stillPath,
                airDate: TMDbAirDate.parse(entry.airDate),
                runtimeSeconds: entry.runtime.map { Double($0) * 60 }
            )
        }
    }

    // MARK: - 分集（季叠加层专属）

    /// 按集号取该集的 TMDB 数据（O(1) 查表）。nil = 这一季没这集 / 不是季叠加层。
    public func episode(number: Int) -> EpisodeEntry? {
        episodesByNumber[number]
    }

    /// 分集标题。
    ///
    /// **为什么分集特别需要它**：服务端对没有元数据的分集常给「第 9 集」这种占位名
    /// （实测库里就有），而 TMDB 有真标题。所以这里与整页文本策略一致：
    /// `preferTMDb` 为真时 TMDB 优先，否则只补服务端**空**的。
    ///
    /// 但**占位名**（`第 N 集` / `Episode N`）无论开关如何都该被 TMDB 顶掉——
    /// 那不是「用户的元数据」，是服务端没数据的表现，留着它等于白白浪费 TMDB 数据。
    ///
    /// **占位判断是双向的**：TMDB 自己也会给占位名——在播新番未播出集的「第 N 集」、
    /// zh-CN 翻译缺失时回落出的本地化占位（实测《学生会也有洞！》2026-10-07 拉的季
    /// 缓存里 S1E3-12 全是「第 N 集」，而服务器后来为已播集刮到了真名；TMDB 占位
    /// 顶掉真名，观感就是「明明有名称，一刷新就没了」）。TMDB 值本身是占位时，
    /// 它不比服务器的真名更可信——真名在服务器手里就保住服务器。
    public func displayEpisodeTitle(number: Int, serverValue: String, preferTMDb: Bool) -> String {
        guard let tmdb = episode(number: number)?.name, !tmdb.isEmpty else { return serverValue }
        if Self.isPlaceholderEpisodeName(tmdb) {
            // 占位对占位（两侧都还没数据）维持原样返回 TMDB 值，与 preferTMDb=true
            // 时的既有行为一致；服务器是**真名**则保住服务器。
            return Self.isPlaceholderEpisodeName(serverValue) ? tmdb : serverValue
        }
        if preferTMDb { return tmdb }
        if serverValue.isEmpty { return tmdb }
        return Self.isPlaceholderEpisodeName(serverValue) ? tmdb : serverValue
    }

    /// 分集简介。规则同上（占位/空都补）。
    public func displayEpisodeOverview(number: Int, serverValue: String?, preferTMDb: Bool) -> String? {
        guard let tmdb = episode(number: number)?.overview, !tmdb.isEmpty else { return serverValue }
        if preferTMDb { return tmdb }
        let server = serverValue ?? ""
        return server.isEmpty ? tmdb : serverValue
    }

    /// 分集剧照路径（服务端缺图时可用）。
    public func episodeStillPath(number: Int) -> String? {
        episode(number: number)?.stillPath
    }

    /// 判断是不是服务端生成的占位集名。
    ///
    /// 覆盖 Jellyfin / Emby 的常见形态：`第 9 集`、`第9集`、`Episode 9`、`第 9 話`。
    /// **刻意不做模糊匹配**：真有个片子把某一集就叫「第 9 集」也无所谓——
    /// 用 TMDB 的标题替换它不会更差。
    static func isPlaceholderEpisodeName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        // ⚠️ 用 `[0-9]` 而**不是** `\d`：实测 ICU 的 `\d` 会匹配中文数字
        // （「九」被 `^\d+$` 判为 true），于是「第九集」这种**真实标题**会被误判成
        // 占位名、被 TMDB 的标题顶掉。占位名是服务端用 ASCII 数字生成的，
        // 只认 `[0-9]` 既够用又不会误伤。
        // 中日文的「第 N 集」**只锚结尾不锚开头**：实测服务端还有
        // 「我的朋友很少 - S01E00 - 第 0 集」这种由文件名派生的形态，
        // 锚了开头就抓不到它（而它显然也是占位名）。
        // 结尾锚定同时保证「第 9 集的秘密」这类真标题不被误伤。
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        return Self.placeholderNameRegexes.contains { $0.firstMatch(in: trimmed, range: range) != nil }
    }

    /// 占位集名正则**只编译一次**：`range(of:options:.regularExpression)` 每次调用
    /// 都会现场编译 ICU 正则，而本方法在分集行渲染路径上（每行一次）。
    /// 语义与逐条 `range(of:options:.regularExpression) != nil` 逐字相同。
    private static let placeholderNameRegexes: [NSRegularExpression] = [
        #"第\s*[0-9]+\s*[集话話]$"#,
        #"^[Ee][Pp]isode\s*[0-9]+$"#,
        #"^[Ee][Pp]\.?\s*[0-9]+$"#,
        #"^[0-9]+$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    // MARK: - 取值（按用户策略决定是否顶替）

    /// 标题：`preferTMDbText` 为真时 TMDB 优先，否则只补空缺。
    ///
    /// TMDB 返回**空串**表示「这门语言没这个字段」，所以判定一律用「非空」。
    public func displayTitle(serverValue: String, preferTMDb: Bool) -> String {
        guard let title, !title.isEmpty else { return serverValue }
        if preferTMDb { return title }
        return serverValue.isEmpty ? title : serverValue
    }

    public func displayOverview(serverValue: String?, preferTMDb: Bool) -> String? {
        let tmdb = overview
        if preferTMDb {
            if let tmdb, !tmdb.isEmpty { return tmdb }
            return serverValue
        }
        let server = serverValue ?? ""
        if !server.isEmpty { return serverValue }
        return (tmdb?.isEmpty ?? true) ? serverValue : tmdb
    }

    public func displayGenres(serverValue: [String], preferTMDb: Bool) -> [String] {
        guard !genres.isEmpty else { return serverValue }
        if preferTMDb { return genres }
        return serverValue.isEmpty ? genres : serverValue
    }

    public func displayRating(serverValue: Double?, preferTMDb: Bool) -> Double? {
        guard let communityRating else { return serverValue }
        if preferTMDb { return communityRating }
        return serverValue ?? communityRating
    }

    public func displayCast(serverValue: [MediaItem.Person], preferTMDb: Bool) -> [MediaItem.Person] {
        guard !cast.isEmpty else { return serverValue }
        // `kind: "Actor"` 不是可选的：演员列表 UI 只显示 `kind == "Actor"` 的条目，
        // 传其它值会让 TMDB 补的演员一个都不显示（而且不报错，最难查的那种）。
        let mapped = cast.map {
            MediaItem.Person(id: Self.personID(forTMDbID: $0.id), name: $0.name,
                             role: $0.character, kind: "Actor")
        }
        if preferTMDb { return mapped }
        return serverValue.isEmpty ? mapped : serverValue
    }

    /// TMDB 演员在 `MediaItem.Person.id` 里的前缀。
    ///
    /// 为什么要加前缀：服务端的演员 id 与 TMDB 的演员 id 是**两套编号**，可能撞号。
    /// 撞了的话「用服务端 id 去问服务端要图」会拿到另一个人的头像——静默错图。
    /// 前缀把两者分开，同时给下游一个明确的判据（见 `profilePath(forPersonID:)`）。
    public static let tmdbPersonPrefix = "tmdb-"

    static func personID(forTMDbID id: Int) -> String {
        "\(tmdbPersonPrefix)\(id)"
    }

    /// 由 `MediaItem.Person.id` 反查 TMDB 头像路径。nil = 这个演员不是 TMDB 来的。
    ///
    /// **必须有这个反查**：演员头像原先一律由「服务端条目 id」拼 URL，而 TMDB 演员的
    /// id 在服务端根本不存在——实测服务端返回 **400**，每个演员一张破图 + 一次白打的
    /// 请求（一页最多 20 个）。调用方据此改走 TMDB CDN（免鉴权）。
    public func profilePath(forPersonID personID: String) -> String? {
        guard personID.hasPrefix(Self.tmdbPersonPrefix),
              let id = Int(personID.dropFirst(Self.tmdbPersonPrefix.count))
        else { return nil }
        return cast.first { $0.id == id }?.profilePath
    }
}

/// 图片取用策略。
public struct TMDbImagePolicy: Sendable {
    /// 是否允许 TMDB 图**顶替**服务端已有的图。
    ///
    /// **默认 true（TMDB 优先）**，与 `TMDbPreferences.replaceExistingImages` 的默认
    /// 保持一致——同一个概念**不能有两个默认值**（这里踩过：结构体 init 默认 false、
    /// 偏好默认 true，于是「生产路径 TMDB 优先、测试里默认只补缺」，用例直接失败）。
    ///
    /// 保留这个开关是因为「谁的图更好」没有客观答案：用户用刮削器精修过的海报被
    /// TMDB 顶掉是**单向损失**，必须留一个关掉的出口。
    public var replacesExisting: Bool

    public init(replacesExisting: Bool = true) {
        self.replacesExisting = replacesExisting
    }
}

/// 把 TMDB 数据接到展示层的**纯函数**集合。
///
/// 不做网络、不碰数据库——输入是服务端条目 + 叠加数据，输出是「该显示什么」。
/// 这样这套策略（文本与图片是否 TMDB 优先）可以脱离 App 单独测。
public enum DisplayMetadata {

    /// 海报 URL：服务端没有、或允许顶替时才用 TMDB。
    ///
    /// - Parameter requestedWidth: 调用点希望的最大宽度（如 400）；
    ///   TMDB 只认固定档位，故按 `TMDbImageSize` 映射。
    /// - Parameter endpoints: 图片根。默认**现读设置**（镜像源），调用点照旧不用管；
    ///   包内用例显式传 `.official`，于是断言与开发机上的镜像偏好无关。
    public static func posterURL(
        serverURL: URL?,
        overlay: TMDbOverlay?,
        requestedWidth: Int,
        policy: TMDbImagePolicy,
        endpoints: TMDbEndpoints = TMDbEndpointSettings().endpoints
    ) -> URL? {
        if serverURL != nil, !policy.replacesExisting { return serverURL }
        guard let overlay else { return serverURL }
        // TMDB 图**免鉴权**（CDN 不校验），所以取 URL 时不需要 auth 头；
        // 调用点传 authHeader 时应对 TMDB URL 传 nil，否则会给 CDN 发无意义的凭证。
        return TMDbImageSize.url(
            path: overlay.posterPath,
            size: TMDbImageSize.nearestPoster(to: requestedWidth),
            endpoints: endpoints) ?? serverURL
    }

    /// 竖屏全屏封面 URL（手机端详情页用）：
    /// - TMDB 优先（`policy.replacesExisting == true`）：无字竖版海报 → 常规 TMDB 竖版海报 → 服务端主海报；
    /// - 保留服务端图（`policy.replacesExisting == false`）：服务端主海报 → TMDB 无字竖版海报 → 常规 TMDB 竖版海报。
    public static func portraitHeroURL(
        serverPosterURL: URL?,
        overlay: TMDbOverlay?,
        requestedWidth: Int,
        policy: TMDbImagePolicy,
        endpoints: TMDbEndpoints = TMDbEndpointSettings().endpoints
    ) -> URL? {
        if serverPosterURL != nil, !policy.replacesExisting { return serverPosterURL }
        guard let overlay else { return serverPosterURL }
        let size = TMDbImageSize.nearestPoster(to: requestedWidth)
        if let clean = TMDbImageSize.url(path: overlay.textlessPosterPath, size: size, endpoints: endpoints) {
            return clean
        }
        return TMDbImageSize.url(path: overlay.posterPath, size: size, endpoints: endpoints) ?? serverPosterURL
    }

    public static func backdropURL(
        serverURL: URL?,
        overlay: TMDbOverlay?,
        requestedWidth: Int,
        policy: TMDbImagePolicy,
        endpoints: TMDbEndpoints = TMDbEndpointSettings().endpoints
    ) -> URL? {
        if serverURL != nil, !policy.replacesExisting { return serverURL }
        guard let overlay else { return serverURL }
        return TMDbImageSize.url(
            path: overlay.backdropPath,
            size: TMDbImageSize.nearest(to: requestedWidth),
            endpoints: endpoints) ?? serverURL
    }

    /// 标题 ClearLogo URL：未入库条目（`serverURL == nil`）也能走 TMDB CDN。
    ///
    /// 与其它图片同一策略：服务端已有 logo 且 `replacesExisting == false` 时保留服务端；
    /// 否则优先 TMDB 的 ClearLogo，TMDB 没有时回落服务端。
    public static func logoURL(
        serverURL: URL?,
        overlay: TMDbOverlay?,
        requestedWidth: Int,
        policy: TMDbImagePolicy,
        endpoints: TMDbEndpoints = TMDbEndpointSettings().endpoints
    ) -> URL? {
        if serverURL != nil, !policy.replacesExisting { return serverURL }
        guard let overlay else { return serverURL }
        return TMDbImageSize.url(
            path: overlay.logoPath,
            size: TMDbImageSize.nearestLogo(to: requestedWidth),
            endpoints: endpoints) ?? serverURL
    }

    /// 该 URL 是否来自 TMDB（决定要不要带服务端认证头）。
    ///
    /// 单独一个判断而不是在各调用点写 `url.host == "image.tmdb.org"`：
    /// 给 CDN 发 Jellyfin 的 `Authorization` 头既无意义、也把凭证多送一处。
    ///
    /// **host 必须跟设置里的图片根走**（镜像源）：写死官方域名的话，镜像模式下
    /// 每张海报都会被判成「服务端图」，于是把 Jellyfin 的 token 发给镜像 CDN。
    public static func isTMDbImage(_ url: URL?) -> Bool {
        isTMDbImage(url, endpoints: TMDbEndpointSettings().endpoints)
    }

    /// 显式端点版本（包内用例 / 需要固定判据的调用方）。
    public static func isTMDbImage(_ url: URL?, endpoints: TMDbEndpoints) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        return host == endpoints.imageHost
    }
}
