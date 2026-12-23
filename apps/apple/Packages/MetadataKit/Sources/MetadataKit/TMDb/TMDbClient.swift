import DiagnosticsKit
import Foundation
import OcPlayerCore

/// TMDB 客户端错误。
public enum TMDbError: Error, Equatable {
    /// 没配置 key → **整个功能禁用**（不是错误，调用方应静默跳过）。
    case notConfigured
    /// key 无效 / 被拒（401）。与「没有补全数据」区分开——那才是真的没数据。
    case unauthorized
    /// 配额用尽（429）。`retryAfter` 是服务端给的秒数。
    case rateLimited(retryAfter: Double?)
    /// 404：该 id 在 TMDB 不存在（`ProviderIds` 里的脏数据会走到这）。
    case notFound
    /// 其它 HTTP 状态。
    case http(status: Int)
    /// 传输层失败（断网 / 超时）。
    case transport(String)
    /// 响应解不出来（TMDB 改 schema）。
    case decoding(String)

    /// 值不值得重试：限流与传输层可重试，其余（401/404/解码）重试也是白搭。
    var isRetryable: Bool {
        switch self {
        case .rateLimited, .transport: true
        case .notConfigured, .unauthorized, .notFound, .http, .decoding: false
        }
    }

    var retryAfter: Double? {
        if case .rateLimited(let seconds) = self { return seconds }
        return nil
    }
}

/// TMDB 客户端。
///
/// 走共享的 `HTTPClient`（传输日志 / 计时 / 错误映射）+ `RetryPolicy`（指数退避、
/// 尊重 429 的 `Retry-After`），与既有 5 个域客户端同形。
///
/// 两处 TMDB 特有的讲究：
///
/// 1. **语言按字段回退**：TMDB 不做语言回退——`language=zh-CN` 时没有中文翻译的字段
///    直接返回**空串**。所以关键字段（标题 / 简介）为空时会再取一次回退语言补上；
///    非关键字段（如分级）缺了就缺了，不为此多打一次请求。
/// 2. **季一次拿全**：`/tv/{id}/season/{n}` 一次返回整季的所有集，
///    而不是每集一个请求——这是控制配额的关键。
public struct TMDbClient: Sendable {

    /// 官方 API 根（镜像未设置时的常值）。
    ///
    /// **请求实际用的根不是它**：是构造时注入的 `endpointProvider()`，生产实现每次
    /// 请求现读 `TMDbEndpointSettings`（设置 → 镜像源 改完即时生效）。这个名字保留
    /// 下来只是为了给「官方是谁」一个可引用的常量（文档、默认值、回退值）。
    public static let baseURL = TMDbEndpoints.official.apiBaseURL

    /// 详情一次性带回来的关联块：演员表 / 图片 / 外部 id（IMDb）/ 分级。
    /// 用 `append_to_response` 把 4 个请求压成 1 个。
    static let appendToResponse = "credits,images,external_ids,content_ratings"

    var usesCoreTransport: Bool { rust != nil }
    private let rust: RustTMDbClient?
    private let credentials: any TMDbCredentialProviding
    private let client: HTTPClient
    private let limiter: TMDbRateLimiter
    private let retryPolicy: RetryPolicy
    private let logger: DiagnosticLogger
    /// 每次请求现取生效端点。**不是构造时快照**：设置页改镜像地址后，
    /// 已经装好的客户端（`TMDbCoordinator` 在 attach 时建一次）也要立刻跟上，
    /// 否则用户得重启 App 才生效。
    private let endpointProvider: @Sendable () -> TMDbEndpoints

    public init(
        session: URLSession,
        credentials: any TMDbCredentialProviding,
        limiter: TMDbRateLimiter = TMDbRateLimiter(),
        retryPolicy: RetryPolicy = RetryPolicy(attempts: 3),
        endpointProvider: (@Sendable () -> TMDbEndpoints)? = nil,
        rustCoreLibraryPath: String? = nil,
        useSharedCore: Bool = true
    ) {
        if useSharedCore, (rustCoreLibraryPath != nil || OcpCoreFeature.isEnabled),
           (rustCoreLibraryPath != nil || OcpCoreFeature.supportsNativeTransport(session.configuration)),
           let core = try? OcpCoreClient(libraryPath: rustCoreLibraryPath) {
            self.rust = RustTMDbClient(core: core)
        } else {
            self.rust = nil
        }
        self.credentials = credentials
        self.client = HTTPClient(session: session, category: "TMDB")
        self.limiter = limiter
        self.retryPolicy = retryPolicy
        self.logger = NetworkLog.logger(category: "TMDB")
        // 不传就用生产实现（读 `UserDefaults`）。包内用例一律显式传，
        // 于是「镜像生效」这件事可以离线断言，且不受本机偏好影响。
        self.endpointProvider = endpointProvider ?? { TMDbEndpointSettings().endpoints }
    }

    /// 是否已配置（未配置时所有方法都抛 `.notConfigured`，调用方应据此整体跳过）。
    public var isConfigured: Bool {
        credentials.apiKey() != nil
    }

    // MARK: - 端点

    /// 电影详情。
    public func movie(id: Int, language: String) async throws -> TMDbEntity {
        try await entity(path: "movie/\(id)", mediaType: .movie, language: language)
    }

    /// 剧集详情。
    public func tv(id: Int, language: String) async throws -> TMDbEntity {
        try await entity(path: "tv/\(id)", mediaType: .tv, language: language)
    }

    /// 合集详情（`/collection/{id}`）。Jellyfin / Emby 的合集（BoxSet）对应它。
    ///
    /// 复用同一条 `entity` 路径：合集响应同样有 `name` / `overview` / `poster_path` /
    /// `backdrop_path`（我们只取这几个 + 图片），带 `append_to_response` 也实测 200
    /// （TMDB 会忽略它不认识的那几个子资源）。
    public func collection(id: Int, language: String) async throws -> TMDbEntity {
        try await entity(path: "collection/\(id)", mediaType: .collection, language: language)
    }

    /// 一季的全部集（**一次请求**）。
    public func season(tvID: Int, seasonNumber: Int, language: String) async throws -> TMDbSeason {
        if let rust {
            guard let key = credentials.apiKey() else { throw TMDbError.notConfigured }
            let endpoint = endpointProvider().apiBaseURL
            return try await limiter.withPermit {
                try await rust.season(id: tvID, number: seasonNumber, key: key, endpoint: endpoint, language: language)
            }
        }
        let data = try await get(path: "tv/\(tvID)/season/\(seasonNumber)", language: language)
        return try TMDbDecoding.season(data, seasonNumber: seasonNumber, fallbackNumber: seasonNumber)
    }

    /// 标题搜索。
    ///
    /// - Parameter year: 电影用 `year`、剧集用 `first_air_date_year`——**两家参数名不同**，
    ///   传错会被静默忽略（返回一堆同名作品），所以在这里按类型分派。
    public func search(
        query: String,
        mediaType: TMDbMediaType,
        year: Int?,
        language: String
    ) async throws -> [TMDbSearchResult] {
        if let rust {
            guard let key = credentials.apiKey() else { throw TMDbError.notConfigured }
            let endpoint = endpointProvider().apiBaseURL
            return try await limiter.withPermit {
                try await rust.search(query: query, type: mediaType, year: year, key: key, endpoint: endpoint, language: language)
            }
        }
        var items: [URLQueryItem] = [URLQueryItem(name: "query", value: query)]
        if let year {
            switch mediaType {
            case .movie: items.append(URLQueryItem(name: "year", value: String(year)))
            case .tv: items.append(URLQueryItem(name: "first_air_date_year", value: String(year)))
            // 季/集没有独立搜索端点；合集走 `/search/collection`（本仓库当前不搜合集，
            // 合集的定位靠成员电影的 `belongs_to_collection`，见 `TMDbEnricher`）。
            case .season, .episode, .collection: break
            }
        }
        let endpoint = mediaType == .movie ? "search/movie" : "search/tv"
        let data = try await get(path: endpoint, language: language, extraQuery: items)
        return try TMDbDecoding.searchResults(data, mediaType: mediaType)
    }

    // MARK: - 请求

    private func entity(path: String, mediaType: TMDbMediaType, language: String) async throws -> TMDbEntity {
        if let rust, let id = Int(path.split(separator: "/").last ?? "") {
            guard let key = credentials.apiKey() else { throw TMDbError.notConfigured }
            let endpoint = endpointProvider().apiBaseURL
            return try await limiter.withPermit {
                try await rust.entity(id: id, type: mediaType, key: key, endpoint: endpoint, language: language)
            }
        }
        let queryItems = [
            URLQueryItem(name: "append_to_response", value: Self.appendToResponse),
            URLQueryItem(name: "include_image_language", value: TMDbLanguage.imageLanguageFilter(for: language)),
        ]
        var primary = try TMDbDecoding.entity(
            try await get(path: path, language: language, extraQuery: queryItems),
            mediaType: mediaType,
            language: language)

        // 关键字段缺翻译（TMDB 返回空串）时，用回退语言补一次。
        // 只在**真的缺**时才多打一个请求——绝大多数中文条目不需要。
        if TMDbLanguage.needsFallback(title: primary.title, overview: primary.overview) {
            let fallback = TMDbLanguage.fallback(for: language)
            if fallback != language,
               let secondary = try? await get(path: path, language: fallback, extraQuery: [
                   URLQueryItem(name: "append_to_response", value: Self.appendToResponse),
                   URLQueryItem(name: "include_image_language", value: TMDbLanguage.imageLanguageFilter(for: fallback)),
               ]) {
                let other = try? TMDbDecoding.entity(secondary, mediaType: mediaType, language: fallback)
                // 逐字段回退：主语言非空即用主语言（**不能整包替换**——
                // 否则中文标题会被英文顶掉）。
                primary.title = TMDbLanguage.pick(primary.title, other?.title)
                primary.overview = TMDbLanguage.pick(primary.overview, other?.overview)
                primary.posterPath = primary.posterPath ?? other?.posterPath
                primary.textlessPosterPath = primary.textlessPosterPath ?? other?.textlessPosterPath
                if primary.logoPaths?.isEmpty != false,
                   let fallbackLogos = other?.logoPaths, !fallbackLogos.isEmpty {
                    primary.logoPaths = fallbackLogos
                }
                primary.backdropPath = primary.backdropPath ?? other?.backdropPath
                if primary.backdropPaths?.isEmpty != false,
                   let fallbackPaths = other?.backdropPaths, !fallbackPaths.isEmpty {
                    primary.backdropPaths = fallbackPaths
                }
                primary.contentRating = primary.contentRating ?? other?.contentRating
            }
        }
        return primary
    }

    private func get(
        path: String,
        language: String,
        extraQuery: [URLQueryItem] = []
    ) async throws -> Data {
        guard let key = credentials.apiKey() else { throw TMDbError.notConfigured }

        var components = URLComponents(
            url: endpointProvider().apiBaseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false)
        var query = extraQuery
        query.append(URLQueryItem(name: "language", value: language))
        var headers: [String: String] = ["Accept": "application/json"]

        // v4（JWT）走 Bearer；v3（32 位十六进制）走查询参数。让用户复制哪个都行。
        if key.hasPrefix("eyJ") {
            headers["Authorization"] = "Bearer \(key)"
        } else {
            query.append(URLQueryItem(name: "api_key", value: key))
        }
        components?.queryItems = query
        guard let url = components?.url else { throw TMDbError.transport("URL 拼接失败") }

        let spec = HTTPRequestSpec(url: url, method: "GET", headers: headers)
        return try await limiter.withPermit {
            try await retryPolicy.run {
                let exchange = try await client.exchange(spec)
                switch exchange.statusCode {
                case 200..<300:
                    return exchange.data
                case 401:
                    throw TMDbError.unauthorized
                case 404:
                    throw TMDbError.notFound
                case 429:
                    throw TMDbError.rateLimited(retryAfter: exchange.retryAfter)
                default:
                    throw TMDbError.http(status: exchange.statusCode)
                }
            } shouldRetry: { error in
                (error as? TMDbError)?.isRetryable ?? false
            } retryAfterProvider: { error in
                (error as? TMDbError)?.retryAfter
            } onRetry: { attempt, error in
                logger.debug("TMDB 重试 attempt=\(attempt)", fields: ["error": .string("\(error)")])
            }
        }
    }
}

// MARK: - 语言

enum TMDbLanguage {
    static func fallback(for language: String) -> String {
        language.lowercased().hasPrefix("zh") ? "en-US" : "en-US"
    }

    /// 关键字段是否缺失到需要补一次回退语言。
    static func needsFallback(title: String?, overview: String?) -> Bool {
        (title ?? "").isEmpty || (overview ?? "").isEmpty
    }

    /// 拼 `include_image_language` 参数，让 `images.posters` 同时带回无字竖图（`null`）。
    static func imageLanguageFilter(for language: String) -> String {
        var langs = ["null"]
        let primary = language
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
        if !primary.isEmpty, primary != "null" {
            langs.append(primary)
        }
        if !langs.contains("en") {
            langs.append("en")
        }
        return langs.joined(separator: ",")
    }

    /// 逐字段回退：**主语言非空即用主语言**。
    ///
    /// TMDB 用空串表示「这门语言没这个字段」，所以判定必须是「非空」而不是「非 nil」——
    /// 用 `??` 会把空串当有效值，英文永远补不上。
    static func pick(_ primary: String?, _ fallback: String?) -> String? {
        if let primary, !primary.isEmpty { return primary }
        guard let fallback, !fallback.isEmpty else { return primary }
        return fallback
    }
}

// MARK: - 解码

/// TMDB 响应 → 模型。宽容解码（字段增删不该让整条补全失败）。
enum TMDbDecoding {

    static func entity(
        _ data: Data,
        mediaType: TMDbMediaType,
        language: String = "zh-CN"
    ) throws -> TMDbEntity {
        let raw = try decode(JSONObject.self, from: data)
        guard let id = raw.int("id") else {
            throw TMDbError.decoding("响应缺 id")
        }
        return TMDbEntity(
            id: id,
            mediaType: mediaType,
            title: mediaType == .movie ? raw.string("title") : raw.string("name"),
            originalTitle: mediaType == .movie ? raw.string("original_title") : raw.string("original_name"),
            releaseDate: mediaType == .movie ? raw.string("release_date") : raw.string("first_air_date"),
            overview: raw.string("overview"),
            posterPath: raw.string("poster_path"),
            textlessPosterPath: textlessPosterPath(from: raw),
            logoPaths: logoPaths(from: raw, preferredLanguage: language),
            backdropPath: raw.string("backdrop_path"),
            backdropPaths: backdropPaths(from: raw),
            voteAverage: raw.double("vote_average"),
            genres: (raw.array("genres") ?? []).compactMap { $0.string("name") },
            cast: cast(from: raw),
            seasons: seasons(from: raw),
            originalLanguage: raw.string("original_language"),
            imdbID: raw["external_ids"]?.string("imdb_id"),
            contentRating: contentRating(from: raw),
            // 只对电影有意义；其它类型解出来是 nil（响应里没有这个键）。
            collectionID: raw["belongs_to_collection"]?.int("id"),
            // 只有 `/collection/{id}` 有 `parts`。空数组与缺失同义（调用方按「没拿到
            // 成员」处理）；缺失键不是解码失败。
            parts: (raw.array("parts") ?? []).compactMap { entry in
                guard let id = entry.int("id") else { return nil }
                return TMDbCollectionPart(
                    id: id,
                    title: entry.string("title"),
                    originalTitle: entry.string("original_title"),
                    overview: entry.string("overview"),
                    posterPath: entry.string("poster_path"),
                    backdropPath: entry.string("backdrop_path"),
                    releaseDate: entry.string("release_date"),
                    voteAverage: entry.double("vote_average"))
            }
        )
    }

    static func season(_ data: Data, seasonNumber: Int, fallbackNumber: Int) throws -> TMDbSeason {
        let raw = try decode(JSONObject.self, from: data)
        let episodes = (raw.array("episodes") ?? []).compactMap { entry -> EpisodeEntry? in
            guard let number = entry.int("episode_number") else { return nil }
            return EpisodeEntry(
                episodeNumber: number,
                name: entry.string("name"),
                overview: entry.string("overview"),
                stillPath: entry.string("still_path"),
                airDate: entry.string("air_date"),
                runtime: entry.int("runtime"),
                voteAverage: entry.double("vote_average"))
        }
        return TMDbSeason(
            seasonNumber: raw.int("season_number") ?? fallbackNumber,
            name: raw.string("name"),
            overview: raw.string("overview"),
            posterPath: raw.string("poster_path"),
            episodes: episodes)
    }

    static func searchResults(_ data: Data, mediaType: TMDbMediaType) throws -> [TMDbSearchResult] {
        let raw = try decode(JSONObject.self, from: data)
        return (raw.array("results") ?? []).compactMap { item -> TMDbSearchResult? in
            guard let id = item.int("id") else { return nil }
            let dateString = mediaType == .movie ? item.string("release_date") : item.string("first_air_date")
            return TMDbSearchResult(
                id: id,
                mediaType: mediaType,
                title: mediaType == .movie ? item.string("title") : item.string("name"),
                originalTitle: mediaType == .movie
                    ? item.string("original_title") : item.string("original_name"),
                overview: item.string("overview"),
                posterPath: item.string("poster_path"),
                year: year(from: dateString),
                popularity: item.double("popularity"))
        }
    }

    /// 从 `images.posters` 里挑出最高质量的无字竖版海报（`iso_639_1 == null`）。
    /// 规则与 Rust Core (`ocp-tmdb::select_textless_poster`) 逐项对齐。
    static func textlessPosterPath(from raw: JSONObject) -> String? {
        guard let posters = raw["images"]?.array("posters"), !posters.isEmpty else { return nil }
        struct Candidate {
            let hasFullWidth: Bool
            let voteAverage: Double
            let voteCount: Int
            let width: Int
            let path: String

            func outranks(_ other: Candidate) -> Bool {
                if hasFullWidth != other.hasFullWidth { return hasFullWidth }
                if voteAverage != other.voteAverage { return voteAverage > other.voteAverage }
                if voteCount != other.voteCount { return voteCount > other.voteCount }
                return width > other.width
            }
        }
        var best: Candidate?
        for entry in posters {
            if let lang = entry.string("iso_639_1"),
               !lang.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                continue
            }
            guard let path = entry.string("file_path"), path.hasPrefix("/") else { continue }
            let width = entry.int("width")
            let height = entry.int("height")
            let aspect: Double? = entry.double("aspect_ratio") ?? {
                guard let width, let height, width > 0, height > 0 else { return nil }
                return Double(width) / Double(height)
            }()
            if let aspect, aspect <= 0 || aspect >= 1 { continue }
            let candidate = Candidate(
                hasFullWidth: width.map { $0 >= 600 } ?? true,
                voteAverage: entry.double("vote_average") ?? 0,
                voteCount: entry.int("vote_count") ?? 0,
                width: width ?? 0,
                path: path
            )
            if let current = best {
                if candidate.outranks(current) { best = candidate }
            } else {
                best = candidate
            }
        }
        return best?.path
    }

    /// 从 `images.backdrops` 里挑出可用的剧照并排好序。
    ///
    /// 排序口径与 Rust Core (`ocp-tmdb::select_backdrops`) 一致：
    /// 票数高者在前，同分看票数、再看宽度，最后按路径稳定排序；最多留 24 张。
    /// 这不是审美偏好，是「同一份 TMDB 数据走 Swift 还是走 Rust 解出来顺序一致」
    /// 的硬要求——顺序不同会让同一部片在两种传输模式下剧照首图不一样。
    ///
    /// 返回空数组（而不是 nil）表示「本次响应没有可用剧照」：即使 `images` 键整个
    /// 缺失也按空数组落盘。调用方据此与旧缓存（nil）区分；镜像不返回该块时最多
    /// 用 `backdrop_path` 兜底一张，不会每次打开详情页都回源。
    static func backdropPaths(from raw: JSONObject) -> [String] {
        guard let entries = raw["images"]?.array("backdrops") else { return [] }
        struct Candidate {
            let path: String
            let voteAverage: Double
            let voteCount: Int
            let width: Int
        }
        var seen = Set<String>()
        var candidates: [Candidate] = []
        for entry in entries {
            guard let path = entry.string("file_path"), path.hasPrefix("/"),
                  seen.insert(path).inserted else { continue }
            let width = entry.int("width") ?? 0
            let height = entry.int("height") ?? 0
            let aspect = entry.double("aspect_ratio") ?? {
                guard width > 0, height > 0 else { return nil }
                return Double(width) / Double(height)
            }()
            // 竖图不是剧照（有些条目把竖版 key art 混进 backdrops）；宽度未知的
            // 不猜，直接放行——缺字段不该把真剧照挡在门外。
            if let aspect, aspect <= 1 { continue }
            candidates.append(Candidate(
                path: path,
                voteAverage: entry.double("vote_average") ?? 0,
                voteCount: entry.int("vote_count") ?? 0,
                width: width))
        }
        candidates.sort { lhs, rhs in
            if lhs.voteAverage != rhs.voteAverage { return lhs.voteAverage > rhs.voteAverage }
            if lhs.voteCount != rhs.voteCount { return lhs.voteCount > rhs.voteCount }
            if lhs.width != rhs.width { return lhs.width > rhs.width }
            return lhs.path < rhs.path
        }
        return candidates.prefix(24).map(\.path)
    }

    /// 从 `images.logos` 里挑出可用的栅格 ClearLogo（过滤 `.svg`）并按语言优先与评分排序。
    ///
    /// 规则与 Rust Core (`ocp-tmdb::select_logo`) 逐项对齐：
    /// 请求主语言（如 `zh`）→ 英文（`en`）→ 无语言标识（`null`）→ 其它语言；
    /// 同档内按均分、票数、宽度降序，最后按路径升序稳定排序。
    static func logoPaths(from raw: JSONObject, preferredLanguage: String) -> [String] {
        guard let entries = raw["images"]?.array("logos") else { return [] }
        let primaryLang = preferredLanguage
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
        struct Candidate {
            let tier: Int
            let voteAverage: Double
            let voteCount: Int
            let width: Int
            let path: String
        }
        var seen = Set<String>()
        var candidates: [Candidate] = []
        for entry in entries {
            guard let path = entry.string("file_path"), path.hasPrefix("/"),
                  !path.lowercased().hasSuffix(".svg"),
                  seen.insert(path).inserted
            else { continue }
            let rawLang = entry.string("iso_639_1")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let lang = (rawLang?.isEmpty == false) ? rawLang : nil
            let tier: Int
            if let lang, !primaryLang.isEmpty, lang == primaryLang {
                tier = 3
            } else if lang == "en" {
                tier = 2
            } else if lang == nil {
                tier = 1
            } else {
                tier = 0
            }
            candidates.append(Candidate(
                tier: tier,
                voteAverage: entry.double("vote_average") ?? 0,
                voteCount: entry.int("vote_count") ?? 0,
                width: entry.int("width") ?? 0,
                path: path
            ))
        }
        candidates.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
            if lhs.voteAverage != rhs.voteAverage { return lhs.voteAverage > rhs.voteAverage }
            if lhs.voteCount != rhs.voteCount { return lhs.voteCount > rhs.voteCount }
            if lhs.width != rhs.width { return lhs.width > rhs.width }
            return lhs.path < rhs.path
        }
        return candidates.prefix(5).map(\.path)
    }

    private static func cast(from raw: JSONObject) -> [CastMember] {
        guard let credits = raw["credits"], let list = credits.array("cast") else { return [] }
        // 只取前 20 位：详情页的演员栏本就只展示十几个，
        // 多存等于把 payload 撑大（TMDB 一部片能返回上百位）。
        return list.prefix(20).compactMap { member -> CastMember? in
            guard let id = member.int("id"), let name = member.string("name") else { return nil }
            return CastMember(id: id, name: name,
                              character: member.string("character"),
                              profilePath: member.string("profile_path"))
        }
    }

    private static func seasons(from raw: JSONObject) -> [SeasonSummary] {
        (raw.array("seasons") ?? []).compactMap { entry -> SeasonSummary? in
            guard let number = entry.int("season_number") else { return nil }
            return SeasonSummary(
                seasonNumber: number,
                name: entry.string("name"),
                overview: entry.string("overview"),
                posterPath: entry.string("poster_path"),
                episodeCount: entry.int("episode_count"))
        }
    }

    /// 从 `content_ratings.results` 里按语言取一条（TMDB 返回多国分级）。
    private static func contentRating(from raw: JSONObject) -> String? {
        guard let results = raw["content_ratings"]?.array("results"), !results.isEmpty else { return nil }
        let preferred = raw.string("__language") ?? "US"
        return (results.first { $0.string("iso_3166_1") == "US" }
            ?? results.first { $0.string("iso_3166_1") == preferred }
            ?? results[0]).string("rating")
    }

    private static func year(from date: String?) -> Int? {
        guard let date, date.count >= 4 else { return nil }
        return Int(date.prefix(4))
    }

    private static func decode(_ type: JSONObject.Type, from data: Data) throws -> JSONObject {
        guard let object = JSONObject.parse(data) else {
            throw TMDbError.decoding("响应不是 JSON 对象")
        }
        return object
    }
}

/// 极简 JSON 取值包装。
///
/// 不用 `JSONDecoder` + 一堆 `Decodable` 结构体：TMDB 的响应字段名多且我们只要其中
/// 十几个，写 20 个 struct 的样板反而更容易在字段改名时漏改。这里把「宽容读取」
/// 收成一个类型，取值失败一律返回 nil（上层按缺字段处理）。
struct JSONObject {
    private let storage: [String: Any]

    /// 从原始字节解析；解析失败返回 nil（错误语义归 `TMDbDecoding`）。
    ///
    /// 用 `JSONSerialization` 而非 `JSONDecoder`：后者只认 `Decodable` 类型，
    /// 拿不到 `[String: Any]` 这种无类型字典，而这里正需要「字段名不写死」的宽容读取。
    static func parse(_ data: Data) -> JSONObject? {
        guard let any = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return JSONObject(storage: any)
    }

    subscript(key: String) -> JSONObject? {
        guard let value = storage[key] as? [String: Any] else { return nil }
        return JSONObject(storage: value)
    }

    func string(_ key: String) -> String? {
        guard let value = storage[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    func int(_ key: String) -> Int? {
        if let value = storage[key] as? Int { return value }
        if let value = storage[key] as? Double { return Int(value) }
        return nil
    }

    func double(_ key: String) -> Double? {
        if let value = storage[key] as? Double { return value }
        if let value = storage[key] as? Int { return Double(value) }
        return nil
    }

    func array(_ key: String) -> [JSONObject]? {
        guard let list = storage[key] as? [[String: Any]] else { return nil }
        return list.map { JSONObject(storage: $0) }
    }

    init(storage: [String: Any]) {
        self.storage = storage
    }
}
