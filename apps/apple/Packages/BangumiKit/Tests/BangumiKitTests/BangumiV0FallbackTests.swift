import Foundation
import Testing

@testable import BangumiKit

/// p1（`next.bgm.tv`）故障时的 v0 读回退。
///
/// 三组断言：
/// 1. v0 wire → p1 DTO 的字段映射（名字、年份、评分、收藏态、单集状态）；
/// 2. 回退判定（只对上游 5xx / 网络层失败降级，4xx 原样抛出）；
/// 3. 服务层接线（p1 500 → 自动读 v0，翻页/用户名参数正确）。
@Suite("Bangumi v0 读回退", .serialized)
struct BangumiV0FallbackTests {
    // MARK: - 素材

    private static let subjectJSON = """
    {
      "id": 568244,
      "type": 2,
      "name": "薬屋のひとりごと 第3期",
      "name_cn": "药屋少女的呢喃 第三季",
      "summary": "猫猫回到花街之后……",
      "date": "2025-10-03",
      "platform": "TV",
      "images": {
        "large": "https://lain.bgm.tv/pic/cover/l/55/e2/568244_e64dA.jpg",
        "common": "https://lain.bgm.tv/r/400/pic/cover/l/55/e2/568244_e64dA.jpg",
        "medium": "https://lain.bgm.tv/r/800/pic/cover/l/55/e2/568244_e64dA.jpg",
        "small": "https://lain.bgm.tv/r/200/pic/cover/l/55/e2/568244_e64dA.jpg",
        "grid": "https://lain.bgm.tv/r/100/pic/cover/l/55/e2/568244_e64dA.jpg"
      },
      "eps": 24,
      "total_episodes": 24,
      "volumes": 0,
      "rating": {
        "rank": 100,
        "total": 1234,
        "count": {"1": 1, "2": 2, "3": 3, "4": 4, "5": 5, "6": 6, "7": 7, "8": 8, "9": 9, "10": 10},
        "score": 8.1
      },
      "collection": {"wish": 1, "collect": 2, "doing": 3, "on_hold": 4, "dropped": 5},
      "tags": [{"name": "TV", "count": 5}],
      "meta_tags": ["TV", "日本"],
      "infobox": [{"key": "话数", "value": "24"}],
      "series": false,
      "nsfw": false,
      "locked": false
    }
    """

    private static let episodeJSON = """
    {
      "id": 1001,
      "subject_id": 3326,
      "type": 0,
      "sort": 1,
      "name": "第1話",
      "name_cn": "第一话",
      "duration": "24:00",
      "airdate": "2010-01-07",
      "comment": 10,
      "disc": 0,
      "desc": "第一集简介"
    }
    """

    private static let collectionJSON = """
    {
      "subject_id": 568244,
      "subject_type": 2,
      "type": 3,
      "rate": 8,
      "ep_status": 5,
      "vol_status": 0,
      "updated_at": "2026-11-30T03:06:50+08:00",
      "private": false,
      "comment": "好看",
      "tags": ["TV"],
      "subject": {
        "id": 568244,
        "type": 2,
        "name": "薬屋のひとりごと 第3期",
        "name_cn": "药屋少女的呢喃 第三季",
        "date": "2025-10-03",
        "images": {"large": "https://lain.bgm.tv/pic/cover/l/55/e2/568244_e64dA.jpg"},
        "eps": 24,
        "volumes": 0,
        "short_summary": "猫猫回到花街之后……",
        "tags": [{"name": "TV", "count": 5}],
        "collection_total": 123,
        "score": 8.1,
        "rank": 100
      }
    }
    """

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try BangumiAPIClient.jsonDecoder.decode(type, from: Data(json.utf8))
    }

    // MARK: - v0 → p1 DTO

    @Test func subjectMapsNameDatePlatformAndRating() throws {
        let subject = try decode(BangumiV0Compatibility.Subject.self, Self.subjectJSON)
        let dto = BangumiV0Compatibility.subjectDTO(subject)

        #expect(dto.id == 568244)
        #expect(dto.name == "薬屋のひとりごと 第3期")
        #expect(dto.nameCN == "药屋少女的呢喃 第三季")
        #expect(dto.type == .anime)
        // v0 只有 date；p1 的 airtime 年是收藏卡片显示年份的来源。
        #expect(dto.airtime.date == "2025-10-03")
        #expect(dto.airtime.year == 2025)
        #expect(dto.airtime.month == 10)
        // 2025-10-03 是周五；p1 的 weekday 以周一=1。
        #expect(dto.airtime.weekday == 5)
        #expect(dto.eps == 24)
        #expect(dto.platform.typeCN == "TV")
        #expect(abs(dto.rating.score - 8.1) < 0.001)
        #expect(dto.rating.rank == 100)
        #expect(dto.rating.count.count == 10)
        #expect(dto.rating.count[9] == 10)
        #expect(dto.collection.doing == 3)
        #expect(dto.collection.onHold == 4)
        #expect(dto.tags.first?.name == "TV")
        #expect(dto.metaTags == ["TV", "日本"])
        #expect(dto.info == "2025-10-03 / TV")
        #expect(dto.images?.large == "https://lain.bgm.tv/pic/cover/l/55/e2/568244_e64dA.jpg")
        // v0 infobox 的 value 是字符串或 [{ "v": … }]，两种都要能进 BangumiInfoboxItem。
        #expect(dto.infobox.first?.key == "话数")
        #expect(dto.infobox.first?.values.first?.text == "24")
        #expect(dto.interest == nil)
    }

    @Test func subjectWithoutDateKeepsZeroAirtime() throws {
        let subject = try decode(
            BangumiV0Compatibility.Subject.self, #"{"id":1,"type":2,"name":"x"}"#)
        let dto = BangumiV0Compatibility.subjectDTO(subject)
        #expect(dto.airtime.date == "")
        #expect(dto.airtime.year == 0)
        #expect(dto.eps == 0)
    }

    @Test func searchMapsToSlimDTO() throws {
        let subject = try decode(BangumiV0Compatibility.Subject.self, Self.subjectJSON)
        let dto = BangumiV0Compatibility.slimSubjectDTO(subject)
        #expect(dto.id == 568244)
        #expect(dto.nameCN == "药屋少女的呢喃 第三季")
        #expect(dto.rating?.score == 8.1)
        #expect(dto.rating?.rank == 100)
        #expect(dto.info == "2025-10-03 / TV")
        #expect(dto.images?.large.isEmpty == false)
        #expect(dto.interest == nil)
    }

    @Test func episodeMapsSubjectIDAndCollectionState() throws {
        let episode = try decode(BangumiV0Compatibility.Episode.self, Self.episodeJSON)
        let dto = BangumiV0Compatibility.episodeDTO(
            episode, subjectID: 3326,
            state: .init(status: 2, updatedAt: 1_700_000_000))
        #expect(dto.id == 1001)
        #expect(dto.subjectID == 3326)
        #expect(dto.type == .main)
        #expect(dto.sort == 1)
        #expect(dto.name == "第1話")
        #expect(dto.nameCN == "第一话")
        #expect(dto.duration == "24:00")
        #expect(dto.airdate == "2010-01-07")
        #expect(dto.collection?.status == 2)
        #expect(dto.collectionTypeEnum == .collect)
    }

    @Test func collectionMapsInterestAndSlimSubject() throws {
        let item = try decode(BangumiV0Compatibility.UserCollection.self, Self.collectionJSON)
        let interest = BangumiV0Compatibility.interestDTO(item)
        let subject = try #require(item.subject)
        let dto = BangumiV0Compatibility.subjectDTO(subject, interest: interest)

        #expect(interest.type == .doing)
        #expect(interest.rate == 8)
        #expect(interest.epStatus == 5)
        #expect(interest.comment == "好看")
        #expect(interest.tags == ["TV"])
        #expect(interest.updatedAt > 0)
        #expect(dto.id == 568244)
        #expect(dto.nameCN == "药屋少女的呢喃 第三季")
        #expect(dto.airtime.year == 2025)
        #expect(dto.eps == 24)
        #expect(abs(dto.rating.score - 8.1) < 0.001)
        #expect(dto.interest?.rate == 8)
        #expect(dto.interest?.type == .doing)
    }

    @Test func episodeCollectionAcceptsIntAndStringUpdatedAt() throws {
        let intJSON = """
        {"episode": \(Self.episodeJSON), "type": 2, "updated_at": 1700000000}
        """
        let stringJSON = """
        {"episode": \(Self.episodeJSON), "type": 3, "updated_at": "1700000001"}
        """
        let intItem = try decode(BangumiV0Compatibility.EpisodeCollection.self, intJSON)
        let stringItem = try decode(BangumiV0Compatibility.EpisodeCollection.self, stringJSON)
        #expect(intItem.updatedAt == 1_700_000_000)
        #expect(intItem.type == 2)
        #expect(stringItem.updatedAt == 1_700_000_001)
        #expect(stringItem.type == 3)
    }

    @Test func onlyNotCollected404MeansNoEpisodeStates() {
        #expect(BangumiV0Compatibility.emptyStates404IsExpected(
            body: #"{"detail":"subject is not collected by user"}"#, offset: 0))
        // 翻到第二页才 404：哪怕 body 是「没收藏」，也只能算故障（不能丢前半页状态）。
        #expect(!BangumiV0Compatibility.emptyStates404IsExpected(
            body: "subject is not collected", offset: 1000))
        // 其它 404（路由/条目不存在）不是「没状态」。
        #expect(!BangumiV0Compatibility.emptyStates404IsExpected(
            body: #"{"title":"Not Found"}"#, offset: 0))
    }

    // MARK: - 回退判定

    @Test func onlyUpstreamFailuresFallBack() {
        func error(_ code: Int) -> Error {
            BangumiError.http(statusCode: code, response: "", requestID: nil)
        }
        #expect(BangumiReadFallback.isUpstreamFailure(error(500)))
        #expect(BangumiReadFallback.isUpstreamFailure(error(502)))
        #expect(BangumiReadFallback.isUpstreamFailure(error(503)))
        #expect(BangumiReadFallback.isUpstreamFailure(error(504)))
        #expect(BangumiReadFallback.isUpstreamFailure(error(520)))
        #expect(!BangumiReadFallback.isUpstreamFailure(error(400)))
        #expect(!BangumiReadFallback.isUpstreamFailure(error(401)))
        #expect(!BangumiReadFallback.isUpstreamFailure(error(404)))
        #expect(!BangumiReadFallback.isUpstreamFailure(BangumiError.requireLogin))
        #expect(!BangumiReadFallback.isUpstreamFailure(BangumiError.ignore("cancelled")))
        #expect(BangumiReadFallback.isUpstreamFailure(BangumiError.network(failure: .timedOut, message: "")))
        #expect(BangumiReadFallback.isUpstreamFailure(BangumiError.network(failure: .cannotConnect, message: "")))
        #expect(!BangumiReadFallback.isUpstreamFailure(BangumiError.network(failure: .secureConnectionFailed, message: "")))
        #expect(!BangumiReadFallback.isUpstreamFailure(CancellationError()))
    }

    @Test func fallsBackAfterServerError() async throws {
        let health = BangumiPrimaryEndpointHealth(cooldown: 60)
        let recorder = Recorder()
        let value: Int = try await BangumiReadFallback.run("t", health: health) {
            await recorder.record("p1")
            throw BangumiError.http(statusCode: 502, response: "", requestID: nil)
        } fallback: {
            await recorder.record("v0")
            return 42
        }
        #expect(value == 42)
        let events = await recorder.events
        #expect(events == ["p1", "v0"])
        #expect(!health.isAvailable)
    }

    @Test func clientErrorsDoNotFallBack() async throws {
        let health = BangumiPrimaryEndpointHealth(cooldown: 60)
        let recorder = Recorder()
        let value: Int? = try? await BangumiReadFallback.run("t", health: health) {
            await recorder.record("p1")
            throw BangumiError.http(statusCode: 400, response: "bad", requestID: nil)
        } fallback: {
            await recorder.record("v0")
            return 1
        }
        #expect(value == nil)
        let events = await recorder.events
        #expect(events == ["p1"])
        #expect(health.isAvailable)
    }

    @Test func cooldownSkipsPrimaryUntilItExpires() async throws {
        let health = BangumiPrimaryEndpointHealth(cooldown: 0.05)
        #expect(health.recordFailure())
        #expect(!health.isAvailable)
        let recorder = Recorder()
        let value = try await BangumiReadFallback.run("t", health: health) {
            await recorder.record("p1")
            return 1
        } fallback: {
            await recorder.record("v0")
            return 2
        }
        #expect(value == 2)
        let firstEvents = await recorder.events
        #expect(firstEvents == ["v0"])

        try await Task.sleep(for: .milliseconds(80))
        #expect(health.isAvailable)
        let recovered = try await BangumiReadFallback.run("t", health: health) {
            await recorder.record("p1")
            return 3
        } fallback: {
            await recorder.record("v0")
            return 4
        }
        #expect(recovered == 3)
        let events = await recorder.events
        #expect(events == ["v0", "p1"])
    }

    // MARK: - 服务层接线（p1 500 → v0）

    @Test func searchFallsBackToV0WhenNextIsDown() async throws {
        let server = MockServer()
        defer { server.stop() }
        let health = BangumiPrimaryEndpointHealth(cooldown: 60)

        let context = TestContext()
        let response = try await BangumiSubjectService.search(
            keyword: "药屋", filter: .anime, limit: 1, offset: 0,
            client: context.client, health: health)
        #expect(response.total == 1)
        #expect(response.data.first?.nameCN == "药屋少女的呢喃 第三季")
        #expect(server.nextRequests == 1)
        #expect(server.apiRequests == 1)
        #expect(!health.isAvailable)
    }

    /// v0 搜索单页最多 20；调用方按 p1 的 limit=30 翻页时，回退层必须聚合两页，
    /// 否则第二次翻页会按 30 前进、漏掉 20–29。
    @Test func searchAggregatesV0PagesToMatchRequestedLimit() async throws {
        let server = MockServer(searchPageSize: 30)
        defer { server.stop() }
        let health = BangumiPrimaryEndpointHealth(cooldown: 60)

        let context = TestContext()
        let response = try await BangumiSubjectService.search(
            keyword: "x", filter: nil, limit: 30, offset: 0,
            client: context.client, health: health)
        #expect(response.data.count == 30)
        #expect(response.total == 30)
        #expect(response.data.first?.id == 1)
        #expect(response.data.last?.id == 30)
        #expect(server.apiRequests == 2)
    }

    /// 服务端把单页压得比请求值更小时（例如搜索上限 20 又被压到更小），
    /// 有 total 就必须继续翻页，不能把「本页不足」当成结束。
    @Test func searchContinuesWhenServerClampsPageBelowRequest() async throws {
        let server = MockServer(searchPageSize: 30, searchMaxPerPage: 7)
        defer { server.stop() }
        let health = BangumiPrimaryEndpointHealth(cooldown: 60)

        let context = TestContext()
        let response = try await BangumiSubjectService.search(
            keyword: "x", filter: nil, limit: 20, offset: 0,
            client: context.client, health: health)
        #expect(response.data.count == 20)
        #expect(response.total == 30)
        #expect(response.data.last?.id == 20)
        #expect(server.apiRequests == 3)
    }

    @Test func collectionsFallBackToV0WithUsernameAndInterest() async throws {
        let server = MockServer(collectionJSON: Self.collectionJSON)
        defer { server.stop() }
        let health = BangumiPrimaryEndpointHealth(cooldown: 60)

        let context = TestContext()
        context.store.auth = BangumiAuth(
            response: .init(accessToken: "token", expiresIn: 3600, refreshToken: "refresh"))
        context.store.setAuthenticated(true)

        let response = try await BangumiCollectionService.getSubjectCollections(
            type: .doing, subjectType: .anime, since: 123, limit: 100, offset: 0,
            client: context.client, username: "868609", health: health)
        #expect(response.total == 1)
        let subject = try #require(response.data.first)
        #expect(subject.nameCN == "药屋少女的呢喃 第三季")
        #expect(subject.interest?.type == .doing)
        #expect(subject.interest?.rate == 8)
        #expect(subject.interest?.epStatus == 5)
        #expect(server.nextRequests == 1)
        #expect(server.apiPath == "/v0/users/868609/collections")
    }

    @Test func episodesFallBackToV0WithMergedWatchState() async throws {
        let server = MockServer(collectionJSON: Self.collectionJSON)
        defer { server.stop() }
        let health = BangumiPrimaryEndpointHealth(cooldown: 60)
        let context = TestContext()
        context.store.auth = BangumiAuth(
            response: .init(accessToken: "token", expiresIn: 3600, refreshToken: "refresh"))
        context.store.setAuthenticated(true)

        let response = try await BangumiEpisodeService.getSubjectEpisodes(
            3326, limit: 100, offset: 0, client: context.client, health: health)
        #expect(response.total == 1)
        let episode = try #require(response.data.first)
        #expect(episode.id == 1001)
        #expect(episode.subjectID == 3326)
        #expect(episode.collection?.status == 2)
        #expect(server.nextRequests == 1)
        #expect(server.apiPaths.contains("/v0/episodes"))
        #expect(server.apiPaths.contains("/v0/users/-/collections/3326/episodes"))
    }

    // MARK: - 夹具

    /// 每个用例一套隔离 defaults / 凭据目录，`deinit` 时清掉，别把测试数据留在
    /// 开发机的测试域里（同包其他用例的约定）。
    private final class TestContext {
        let client: BangumiAPIClient
        let store: BangumiStore
        private let suite: String
        private let defaults: UserDefaults
        private let credentials: URL

        init() {
            suite = "bangumi-v0-\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
            credentials = IsolatedCredentials.makeDirectory()
            store = BangumiStore(defaults: defaults, credentialsDirectory: credentials)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [OAuthMockURLProtocol.self]
            client = BangumiAPIClient(
                store: store,
                sessionFactory: { _ in URLSession(configuration: configuration) })
        }

        deinit {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: credentials)
        }
    }

    private actor Recorder {
        private(set) var events: [String] = []
        func record(_ event: String) { events.append(event) }
    }

    /// 固定官方 host 的 mock：`next.bgm.tv` 一律 500，`api.bgm.tv` 返回 v0 素材。
    /// 用固定 host 是因为 `BangumiURL` 的官方域名是常量；这两个 host 由本 suite
    /// 独占（其他套件用随机 host 或本地地址），所以 `.serialized` 足够。
    private final class MockServer: @unchecked Sendable {
        private let lock = NSLock()
        private var nextCount = 0
        private var apiCount = 0
        private var paths: [String] = []

        private let searchPageSize: Int?
        private let searchMaxPerPage: Int?

        init(collectionJSON: String = "{}", searchPageSize: Int? = nil, searchMaxPerPage: Int? = nil) {
            self.searchPageSize = searchPageSize
            self.searchMaxPerPage = searchMaxPerPage
            OAuthMockURLProtocol.register(host: "next.bgm.tv") { request in
                self.lock.lock(); self.nextCount += 1; self.lock.unlock()
                return Self.response(request, status: 500, body: #"{"error":"origin"}"#)
            }
            OAuthMockURLProtocol.register(host: "api.bgm.tv") { request in
                let path = request.url?.path ?? ""
                self.lock.lock(); self.apiCount += 1; self.paths.append(path); self.lock.unlock()
                switch path {
                case "/v0/search/subjects":
                    if let pageSize = self.searchPageSize {
                        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                            .queryItems ?? []
                        let offset = Int(query.first { $0.name == "offset" }?.value ?? "0") ?? 0
                        let limit = Int(query.first { $0.name == "limit" }?.value ?? "20") ?? 20
                        let clamped = min(limit, self.searchMaxPerPage ?? limit)
                        let count = min(clamped, max(0, pageSize - offset))
                        let items = (offset..<(offset + count)).map {
                            "{\"id\":\($0 + 1),\"type\":2,\"name\":\"item\($0 + 1)\"}"
                        }
                        return Self.response(
                            request, status: 200,
                            body: "{\"data\":[\(items.joined(separator: ","))],\"total\":\(pageSize)}")
                    }
                    return Self.response(request, status: 200, body: """
                    {"data":[\(BangumiV0FallbackTests.subjectJSON)],"total":1,"limit":1,"offset":0}
                    """)
                case "/v0/users/868609/collections":
                    return Self.response(request, status: 200, body: """
                    {"data":[\(collectionJSON)],"total":1,"limit":100,"offset":0}
                    """)
                case "/v0/episodes":
                    return Self.response(request, status: 200, body: """
                    {"data":[\(BangumiV0FallbackTests.episodeJSON)],"total":1,"limit":100,"offset":0}
                    """)
                case "/v0/users/-/collections/3326/episodes":
                    return Self.response(request, status: 200, body: """
                    {"data":[{"episode":\(BangumiV0FallbackTests.episodeJSON),"type":2,"updated_at":1700000000}],"total":1,"limit":1000,"offset":0}
                    """)
                default:
                    return Self.response(request, status: 404, body: #"{"title":"Not Found"}"#)
                }
            }
        }

        func stop() {
            OAuthMockURLProtocol.unregister(host: "next.bgm.tv")
            OAuthMockURLProtocol.unregister(host: "api.bgm.tv")
        }

        var nextRequests: Int {
            lock.lock(); defer { lock.unlock() }
            return nextCount
        }

        var apiRequests: Int {
            lock.lock(); defer { lock.unlock() }
            return apiCount
        }

        var apiPath: String? {
            lock.lock(); defer { lock.unlock() }
            return paths.last
        }

        var apiPaths: [String] {
            lock.lock(); defer { lock.unlock() }
            return paths
        }

        private static func response(
            _ request: URLRequest, status: Int, body: String
        ) -> (HTTPURLResponse, Data) {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            return (response, Data(body.utf8))
        }
    }
}
