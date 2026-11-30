import DiagnosticsKit
import Foundation

/// `next.bgm.tv`（p1）故障时的降级状态。
///
/// 只服务**读**路径。写操作（如章节标记）仍走 p1：它们需要服务端的最新状态，
/// 断流时本来也无法可靠完成；条目收藏的写入本来就是 v0，与这层回退无关。
/// 故障被观察到之后进入冷却窗口，窗口内读请求
/// 直接走 `api.bgm.tv`（v0；镜像开启时是 `api.<mirror>`），避免每个页面请求都先撞一次
/// p1 的三连重试。
///
/// 冷却结束后的第一个读请求会重新探测 p1：成功就恢复主线路，失败就再进冷却。
final class BangumiPrimaryEndpointHealth: @unchecked Sendable {
    static let shared = BangumiPrimaryEndpointHealth()

    /// Cloudflare 对源站故障建议的 `retry-after` 是 60 秒；取同一个量级。
    static let defaultCooldown: TimeInterval = 60

    private let lock = NSLock()
    private let cooldown: TimeInterval
    private var blockedUntil: Date?

    init(cooldown: TimeInterval = BangumiPrimaryEndpointHealth.defaultCooldown) {
        self.cooldown = cooldown
    }

    var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let blockedUntil else { return true }
        return Date() >= blockedUntil
    }

    /// 返回 true 表示这次失败让它**刚**进入冷却（调用方据此只记一条警告）。
    @discardableResult
    func recordFailure() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasCoolingDown = blockedUntil.map { Date() < $0 } ?? false
        blockedUntil = Date().addingTimeInterval(cooldown)
        return !wasCoolingDown
    }

    func recordSuccess() {
        lock.lock()
        defer { lock.unlock() }
        blockedUntil = nil
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        blockedUntil = nil
    }
}

/// p1 → v0 读回退的判定与编排。
///
/// **不吞掉原始错误**：4xx（参数、权限、未登录）不降级——换接口只会得到同样的失败，
/// 还会把真实的用户错误藏起来；只有上游不可用（Cloudflare 源站 5xx / 网络层失败）
/// 才值得换一条官方线路再读一次。
enum BangumiReadFallback {
    static func isUpstreamFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        guard let error = error as? BangumiError else { return false }
        switch error {
        case .http(let statusCode, _, _):
            return (500...599).contains(statusCode)
        case .network(let failure, _):
            switch failure {
            case .timedOut, .cannotConnect, .cannotResolveHost, .noConnection:
                return true
            default:
                return false
            }
        default:
            return false
        }
    }

    /// 先试 `primary`（p1），只在它**不可用**时试 `fallback`（v0）。
    ///
    /// `health` 可注入，测试用它验证「冷却窗口内不再探测主接口」而不用改全局单例。
    static func run<T>(
        _ operation: String,
        health: BangumiPrimaryEndpointHealth = .shared,
        primary: () async throws -> T,
        fallback: () async throws -> T
    ) async throws -> T {
        if health.isAvailable {
            do {
                let value = try await primary()
                health.recordSuccess()
                return value
            } catch {
                guard isUpstreamFailure(error) else { throw error }
                if health.recordFailure() {
                    BangumiNetworkLog.logger.warning(
                        "主接口（next）不可用，读请求降级到 v0 operation=\(operation) error=\(error)")
                } else {
                    BangumiNetworkLog.logger.debug(
                        "主接口（next）仍在冷却，读请求降级到 v0 operation=\(operation)")
                }
            }
        } else {
            BangumiNetworkLog.logger.debug(
                "主接口（next）冷却中，读请求直接走 v0 operation=\(operation)")
        }

        try Task.checkCancellation()
        do {
            return try await fallback()
        } catch {
            BangumiNetworkLog.logger.warning(
                "v0 回退失败 operation=\(operation) error=\(error)")
            throw error
        }
    }
}

/// 官方 v0 API（`api.bgm.tv`）→ BangumiKit 现有 p1 DTO 的适配层。
///
/// p1（next）与 v0 的字段形状不同：p1 是 camelCase + 对象化的 `platform` / `airtime`，
/// v0 是 snake_case + 字符串 `platform` / `date`。这里统一在**服务层边界**转成 p1 形状，
/// 上层（视图、Rust 同步、数据库）不需要知道本次数据来自哪一代接口。
///
/// ## 覆盖范围（只读）
///
/// - 搜索 / 条目详情 / 章节列表 / 收藏列表；
/// - 登录时额外合并单集收藏态（v0 的章节接口不内嵌这个状态）。
///
/// ## 已知差异（可接受的降级）
///
/// - v0 收藏列表不支持 `since` 增量，回退时按全量分页；
/// - 收藏列表的 `subject` 是 SlimSubject，缺 `platform` / 全站收藏数；
/// - 搜索结果不含个人收藏状态（p1 搜索会内嵌 `interest`）。
enum BangumiV0Compatibility {
    // MARK: - v0 wire 模型

    private struct Page<Element: Decodable & Sendable>: Decodable, Sendable {
        var data: [Element]
        var total: Int?
    }

    struct Subject: Decodable, Sendable {
        var id: Int
        var type: Int
        var name: String
        var nameCn: String?
        var summary: String?
        var date: String?
        var platform: String?
        var images: BangumiSubjectImages?
        var eps: Int?
        var totalEpisodes: Int?
        var volumes: Int?
        var rating: BangumiSubjectRating?
        var collection: BangumiSubjectCollection?
        var tags: [BangumiTag]?
        var metaTags: [String]?
        var infobox: [BangumiInfoboxItem]?
        var series: Bool?
        var nsfw: Bool?
        var locked: Bool?
    }

    struct SlimSubject: Decodable, Sendable {
        var id: Int
        var type: Int
        var name: String
        var nameCn: String?
        var date: String?
        var images: BangumiSubjectImages?
        var eps: Int?
        var volumes: Int?
        var shortSummary: String?
        var tags: [BangumiTag]?
        var collectionTotal: Int?
        var score: Double?
        var rank: Int?
    }

    struct Episode: Decodable, Sendable {
        var id: Int
        var subjectId: Int?
        var type: Int?
        var sort: Double?
        var name: String?
        var nameCn: String?
        var duration: String?
        var airdate: String?
        var comment: Int?
        var disc: Int?
        var desc: String?
    }

    struct UserCollection: Decodable, Sendable {
        /// v0 的收藏条目通常带 `subject`，但 schema 不保证；缺了就跳过这一条，
        // 别让一个坏条目毁掉整页回退。
        var subject: SlimSubject?
        var type: Int?
        var rate: Int?
        var epStatus: Int?
        var volStatus: Int?
        var updatedAt: String?
        var `private`: Bool?
        var comment: String?
        var tags: [String]?
    }

    /// `updated_at` 在 v0 的规范里是 unix 秒，但历史响应里出现过字符串形态；
    /// 两种都收，解析失败按「未知」处理（0），不因一个可选字段毁掉整页。
    struct EpisodeCollection: Decodable, Sendable {
        var episode: Episode
        var type: Int?
        var updatedAt: Int?

        enum CodingKeys: String, CodingKey {
            case episode
            case type
            case updatedAt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.episode = try container.decode(Episode.self, forKey: .episode)
            self.type = try container.decodeIfPresent(Int.self, forKey: .type)
            if let value = try? container.decode(Int.self, forKey: .updatedAt) {
                self.updatedAt = value
            } else if let value = try? container.decode(String.self, forKey: .updatedAt),
                      let seconds = Int(value) {
                self.updatedAt = seconds
            } else {
                self.updatedAt = nil
            }
        }
    }

    // MARK: - 读接口

    static func search(
        keyword: String,
        filter: BangumiSubjectType?,
        limit: Int,
        offset: Int,
        client: BangumiAPIClient
    ) async throws -> BangumiPagedDTO<BangumiSlimSubjectDTO> {
        // v0 搜索一页最多 20 条（请求 30/50/100 都会被压回 20）。上层按 p1 的
        // limit/offset 翻页，所以这里要**聚合多页**凑齐请求的窗口，否则下一页
        // 会按调用方的 limit 前进、漏掉中间的条目。
        let page = try await paginated(limit: limit, offset: offset, pageSize: 20) { cursor, take in
            let url = BangumiURL.api(path: "v0/search/subjects").appending(queryItems: [
                URLQueryItem(name: "limit", value: String(take)),
                URLQueryItem(name: "offset", value: String(cursor)),
            ])
            let data = try await client.request(
                url: url, method: "POST",
                body: BangumiSubjectService.searchRequestBody(keyword: keyword, filter: filter),
                auth: .disabled)
            let page: Page<Subject> = try await client.decodeResponse(data)
            return (page.data, page.total)
        }
        return BangumiPagedDTO(
            data: page.data.map { slimSubjectDTO($0) },
            total: page.total)
    }

    static func subject(_ subjectId: Int, client: BangumiAPIClient) async throws -> BangumiSubjectDTO {
        let data = try await client.request(
            url: BangumiURL.api(path: "v0/subjects/\(subjectId)"), method: "GET", auth: .disabled)
        let subject: Subject = try await client.decodeResponse(data)
        return subjectDTO(subject)
    }

    static func episodes(
        _ subjectId: Int,
        limit: Int,
        offset: Int,
        client: BangumiAPIClient
    ) async throws -> BangumiPagedDTO<BangumiEpisodeDTO> {
        // v0 章节接口一页最多 1000（p1 同步也用 1000），超过就聚合。
        let page = try await paginated(limit: limit, offset: offset, pageSize: 1000) { cursor, take in
            let url = BangumiURL.api(path: "v0/episodes").appending(queryItems: [
                URLQueryItem(name: "subject_id", value: String(subjectId)),
                URLQueryItem(name: "limit", value: String(take)),
                URLQueryItem(name: "offset", value: String(cursor)),
            ])
            let data = try await client.request(url: url, method: "GET", auth: .disabled)
            let page: Page<Episode> = try await client.decodeResponse(data)
            return (page.data, page.total)
        }
        let states = try await episodeStates(subjectId: subjectId, client: client)
        return BangumiPagedDTO(
            data: page.data.map { episodeDTO($0, subjectID: subjectId, state: states[$0.id]) },
            total: page.total)
    }

    static func collections(
        username: String,
        type: BangumiCollectionType,
        subjectType: BangumiSubjectType,
        since: Int,
        limit: Int,
        offset: Int,
        client: BangumiAPIClient
    ) async throws -> BangumiPagedDTO<BangumiSubjectDTO> {
        if since > 0, offset == 0 {
            BangumiNetworkLog.logger.info("v0 收藏列表回退：不支持 since 增量，按全量分页")
        }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        let escaped = username.addingPercentEncoding(withAllowedCharacters: allowed) ?? username
        // v0 收藏接口一页最多 100（>100 直接 400）；上层按 p1 的 limit/offset 翻页，
        // 请求超过 100 时聚合多页凑齐窗口。
        let page = try await paginated(limit: limit, offset: offset, pageSize: 100) { cursor, take in
            var queryItems = [
                URLQueryItem(name: "limit", value: String(take)),
                URLQueryItem(name: "offset", value: String(cursor)),
            ]
            if subjectType != .none {
                queryItems.append(URLQueryItem(name: "subject_type", value: String(subjectType.rawValue)))
            }
            if type != .none {
                queryItems.append(URLQueryItem(name: "type", value: String(type.rawValue)))
            }
            let url = BangumiURL.api(path: "v0/users/\(escaped)/collections")
                .appending(queryItems: queryItems)
            let data = try await client.request(url: url, method: "GET", auth: .auto)
            let page: Page<UserCollection> = try await client.decodeResponse(data)
            return (page.data, page.total)
        }
        let mapped = page.data.compactMap { item in
            item.subject.map { subjectDTO($0, interest: interestDTO(item)) }
        }
        if mapped.count < page.data.count {
            BangumiNetworkLog.logger.warning(
                "v0 收藏回退：\(page.data.count - mapped.count) 条缺 subject，已跳过")
        }
        return BangumiPagedDTO(data: mapped, total: page.total)
    }

    /// 当前账号的 ``GET /v0/users/{username}/…`` 路径名。profile 缺 username 时
    /// 退回数字 id——服务端两种都认（与 `BangumiContext.currentUsername` 同口径）。
    static var currentUsername: String? {
        guard let profile = BangumiStore.shared.profile else { return nil }
        if !profile.username.isEmpty { return profile.username }
        return profile.id > 0 ? String(profile.id) : nil
    }

    /// 按调用方的 `limit/offset` 聚合 v0 的分页结果。
    ///
    /// 三家的每页上限不同（搜索 20、收藏 100、章节 1000），而 p1 的调用方按自己的
    /// `limit` 前进 offset；不聚合就会漏条目。`pageSize` 是**单次 v0 请求**的上限。
    private static func paginated<Element>(
        limit: Int, offset: Int, pageSize: Int,
        fetch: (Int, Int) async throws -> (items: [Element], total: Int?)
    ) async throws -> (data: [Element], total: Int) {
        let requested = max(1, limit)
        let chunkSize = max(1, min(pageSize, requested))
        var items: [Element] = []
        var cursor = max(0, offset)
        var total: Int?
        while items.count < requested {
            let take = min(chunkSize, requested - items.count)
            let page = try await fetch(cursor, take)
            total = page.total ?? total
            if page.items.isEmpty { break }
            items.append(contentsOf: page.items)
            cursor += page.items.count
            if let total, cursor >= total { break }
            // 服务端可能把 `take` 压到更低（各 v0 接口每页上限不同）。只有拿不到
            // `total` 时才把「本页不足 take」当成结束；有 total 就继续翻到总数。
            if page.items.count < take, total == nil { break }
        }
        return (data: items, total: total ?? (offset + items.count))
    }

    // MARK: - 单集收藏态

    /// 登录时把 v0 的单集收藏态合并进章节列表。
    ///
    /// p1 的章节列表在登录态下内嵌 `collection`，v0 没有；不合并的话详情页的
    /// 「已看」格子会在回退期间全部归零（`authoritativeCollection: true` 时
    /// 缺失即未看）。所以这里**失败就抛**，宁可整次同步失败，也不写回错误的进度。
    ///
    /// 404 只有在**首页**且服务端明确回答「没收藏」时才当成「没有单集状态」；
    /// 其它 404（路由/条目不存在）和翻到一半才 404 都按故障抛出——后者如果当作
    /// 空数组返回，`authoritativeCollection: true` 会把本地「已看」全部清零。
    static func emptyStates404IsExpected(body: String, offset: Int) -> Bool {
        offset == 0 && body.contains(BangumiCollectionService.notCollectedMarker)
    }

    static func episodeStates(
        subjectId: Int, client: BangumiAPIClient
    ) async throws -> [Int: BangumiEpisodeCollectionStatus] {
        guard await client.isAuthenticated() else { return [:] }
        var states: [Int: BangumiEpisodeCollectionStatus] = [:]
        var offset = 0
        let limit = 1000
        while true {
            let url = BangumiURL.api(path: "v0/users/-/collections/\(subjectId)/episodes")
                .appending(queryItems: [
                    URLQueryItem(name: "limit", value: String(limit)),
                    URLQueryItem(name: "offset", value: String(offset)),
                ])
            do {
                let data = try await client.request(url: url, method: "GET", auth: .required)
                let page: Page<EpisodeCollection> = try await client.decodeResponse(data)
                for item in page.data {
                    states[item.episode.id] = BangumiEpisodeCollectionStatus(
                        status: item.type ?? 0, updatedAt: item.updatedAt)
                }
                if page.data.isEmpty { break }
                offset += page.data.count
                if let total = page.total {
                    if offset >= total { break }
                } else if page.data.count < limit {
                    break
                }
            } catch BangumiError.notFound(let body) {
                guard emptyStates404IsExpected(body: body, offset: offset) else {
                    throw BangumiError.notFound(body)
                }
                BangumiNetworkLog.logger.info(
                    "v0 单集状态：条目未收藏，按无状态处理 subject=\(subjectId)")
                break
            }
        }
        return states
    }

    // MARK: - v0 → p1 DTO 转换

    static func subjectDTO(_ subject: Subject) -> BangumiSubjectDTO {
        var dto = BangumiSubjectDTO(id: subject.id)
        dto.name = subject.name
        dto.nameCN = subject.nameCn ?? ""
        dto.type = BangumiSubjectType(subject.type)
        dto.summary = subject.summary ?? ""
        dto.images = subject.images
        dto.eps = subject.eps ?? subject.totalEpisodes ?? 0
        dto.volumes = subject.volumes ?? 0
        dto.rating = subject.rating ?? BangumiSubjectRating()
        dto.collection = subject.collection ?? [:]
        dto.tags = subject.tags ?? []
        dto.metaTags = subject.metaTags ?? []
        dto.infobox = subject.infobox ?? []
        dto.airtime = airtime(from: subject.date)
        dto.platform = BangumiSubjectPlatform(name: subject.platform ?? "")
        dto.series = subject.series ?? false
        dto.nsfw = subject.nsfw ?? false
        dto.locked = subject.locked ?? false
        dto.info = infoLine(date: subject.date, platform: subject.platform)
        return dto
    }

    static func slimSubjectDTO(_ subject: Subject) -> BangumiSlimSubjectDTO {
        var dto = BangumiSlimSubjectDTO()
        dto.id = subject.id
        dto.images = subject.images
        dto.info = infoLine(date: subject.date, platform: subject.platform)
        dto.rating = subject.rating
        dto.locked = subject.locked ?? false
        dto.metaTags = subject.metaTags ?? []
        dto.name = subject.name
        dto.nameCN = subject.nameCn ?? ""
        dto.nsfw = subject.nsfw ?? false
        dto.type = BangumiSubjectType(subject.type)
        return dto
    }

    /// 收藏列表里的 `subject` 是 SlimSubject：缺的字段用默认值补，**不伪造**
    /// 拿不到的值（例如 `platform` / 全站收藏数）。
    static func subjectDTO(
        _ subject: SlimSubject, interest: BangumiSubjectInterest?
    ) -> BangumiSubjectDTO {
        var dto = BangumiSubjectDTO(id: subject.id)
        dto.name = subject.name
        dto.nameCN = subject.nameCn ?? ""
        dto.type = BangumiSubjectType(subject.type)
        dto.summary = subject.shortSummary ?? ""
        dto.images = subject.images
        dto.eps = subject.eps ?? 0
        dto.volumes = subject.volumes ?? 0
        dto.tags = subject.tags ?? []
        dto.airtime = airtime(from: subject.date)
        dto.info = infoLine(date: subject.date, platform: nil)
        var rating = BangumiSubjectRating()
        rating.score = Float(subject.score ?? 0)
        rating.rank = subject.rank ?? 0
        dto.rating = rating
        dto.interest = interest
        return dto
    }

    static func episodeDTO(
        _ episode: Episode,
        subjectID: Int,
        state: BangumiEpisodeCollectionStatus?
    ) -> BangumiEpisodeDTO {
        BangumiEpisodeDTO(
            id: episode.id,
            subjectID: episode.subjectId ?? subjectID,
            type: BangumiEpisodeType(episode.type ?? 0),
            sort: Float(episode.sort ?? 0),
            name: episode.name ?? "",
            nameCN: episode.nameCn ?? "",
            duration: episode.duration ?? "",
            airdate: episode.airdate ?? "",
            comment: episode.comment ?? 0,
            disc: episode.disc ?? 0,
            desc: episode.desc,
            collection: state)
    }

    static func interestDTO(_ collection: UserCollection) -> BangumiSubjectInterest {
        let updatedAt = BangumiCollectionTimestamp.epochSeconds(from: collection.updatedAt)
        if updatedAt == nil {
            // `0` 会让 collectedAt 归零、掉出「最近收藏」排序；先记一条，别静默。
            BangumiNetworkLog.logger.warning(
                "v0 收藏回退：updated_at 解析失败 subject=\(collection.subject?.id ?? 0) value=\(collection.updatedAt ?? "nil")")
        }
        return BangumiSubjectInterest(
            comment: collection.comment ?? "",
            epStatus: collection.epStatus ?? 0,
            volStatus: collection.volStatus ?? 0,
            private: collection.private ?? false,
            rate: collection.rate ?? 0,
            tags: collection.tags ?? [],
            type: BangumiCollectionType(collection.type ?? 0),
            updatedAt: updatedAt ?? 0)
    }

    // MARK: - 展示字段

    /// v0 只有 `date`（`yyyy-MM-dd`），p1 的 `airtime` 是拆开的年月日 + 星期。
    /// 星期换算：`Calendar` 的周日=1，p1 用周一=1。
    static func airtime(from date: String?) -> BangumiSubjectAirtime {
        guard let date, date.count >= 10,
              let parsed = dayParser.date(from: String(date.prefix(10))) else {
            return BangumiSubjectAirtime(date: date)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let components = calendar.dateComponents([.year, .month, .weekday], from: parsed)
        var airtime = BangumiSubjectAirtime(date: String(date.prefix(10)))
        airtime.year = components.year ?? 0
        airtime.month = components.month ?? 0
        if let weekday = components.weekday {
            airtime.weekday = (weekday + 5) % 7 + 1
        }
        return airtime
    }

    /// p1 的 `info` 是「日期 / 平台 / 标签」的展示行；v0 没有这一列，
    /// 用能拿到的两段拼一个同形的短行（拿不到就空串，UI 会自动隐藏）。
    static func infoLine(date: String?, platform: String?) -> String {
        [date, platform]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
    }

    /// 共享的 `yyyy-MM-dd` 解析器（`DateFormatter` 每次新建约 44 µs）。
    private static let dayParser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}
