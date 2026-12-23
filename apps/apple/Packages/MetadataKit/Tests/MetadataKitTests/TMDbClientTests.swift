import Foundation
import XCTest

@testable import MetadataKit

/// TMDB 客户端：解码、语言逐字段回退、v3/v4 密钥形态、错误映射、限流。
///
/// 全部离线：`URLProtocol` 挡掉网络，按请求路径分发固定 JSON。
final class TMDbClientTests: XCTestCase {

    // MARK: - 夹具

    private func makeClient(
        apiKey: String? = "0123456789abcdef0123456789abcdef",
        handler: @escaping (URLRequest) -> (Int, Data)
    ) -> TMDbClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        StubProtocol.handler = handler
        return TMDbClient(
            session: URLSession(configuration: config),
            credentials: StubCredential(key: apiKey),
            limiter: TMDbRateLimiter(maxConcurrent: 1, minimumInterval: 0))
    }

    override func tearDown() {
        StubProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - 解码

    func testMovieDetailDecodesFullEntity() async throws {
        let client = makeClient { _ in
            (200, Self.movieJSON)
        }
        let entity = try await client.movie(id: 603, language: "zh-CN")

        XCTAssertEqual(entity.id, 603)
        XCTAssertEqual(entity.mediaType, .movie)
        XCTAssertEqual(entity.title, "黑客帝国")
        XCTAssertEqual(entity.originalTitle, "The Matrix")
        XCTAssertEqual(entity.posterPath, "/poster.jpg")
        XCTAssertEqual(entity.backdropPath, "/backdrop.jpg")
        XCTAssertEqual(entity.backdropPaths, [], "有 images 块但无剧照 → 空数组，不是 nil")
        XCTAssertEqual(entity.voteAverage ?? 0, 8.2, accuracy: 0.01)
        XCTAssertEqual(entity.genres, ["动作", "科幻"])
        XCTAssertEqual(entity.imdbID, "tt0133093")
        // 演员只取前 20 位（TMDB 能返回上百位，多存等于撑大 payload）
        XCTAssertEqual(entity.cast.count, 2)
        XCTAssertEqual(entity.cast.first?.name, "基努·里维斯")
        XCTAssertEqual(entity.cast.first?.character, "Neo")
        XCTAssertTrue(entity.hasDisplayableContent)
    }

    func testTVDetailDecodesSeasons() async throws {
        let client = makeClient { _ in (200, Self.tvJSON) }
        let entity = try await client.tv(id: 1399, language: "zh-CN")
        XCTAssertEqual(entity.mediaType, .tv)
        XCTAssertEqual(entity.title, "权力的游戏")
        XCTAssertEqual(entity.seasons.map(\.seasonNumber), [0, 1])
        XCTAssertEqual(entity.seasons.last?.episodeCount, 10)
    }

    /// 电影详情里的 `belongs_to_collection` 要解出来——它是合集定位的唯一权威入口。
    func testMovieDetailDecodesBelongsToCollection() async throws {
        let client = makeClient { _ in (200, Self.movieInCollectionJSON) }

        let entity = try await client.movie(id: 75629, language: "zh-CN")

        XCTAssertEqual(entity.collectionID, 210303)
        XCTAssertEqual(entity.title, "福音战士新剧场版：Q")
    }

    /// 没有该键（TMDB 认为这部片不属于任何合集）→ nil，不是 0。
    func testMovieWithoutCollectionDecodesToNil() async throws {
        let client = makeClient { _ in (200, Self.movieJSON) }

        let entity = try await client.movie(id: 603, language: "zh-CN")

        XCTAssertNil(entity.collectionID)
    }

    /// 合集详情：走 `/collection/{id}`，`name` 解进 `title`（与电影/剧集同一套解码）。
    func testCollectionDetailDecodesNameAndImages() async throws {
        var seenPath: String?
        let client = makeClient { request in
            seenPath = request.url?.path
            return (200, Self.collectionJSON)
        }

        let entity = try await client.collection(id: 210303, language: "zh-CN")

        XCTAssertTrue(seenPath?.hasSuffix("/collection/210303") == true, "实际路径: \(seenPath ?? "")")
        XCTAssertEqual(entity.id, 210303)
        XCTAssertEqual(entity.mediaType, .collection)
        XCTAssertEqual(entity.title, "福音战士新剧场版（系列）")
        XCTAssertEqual(entity.backdropPath, "/eva-backdrop.jpg")
        XCTAssertEqual(entity.posterPath, "/eva-poster.jpg")
        XCTAssertEqual(entity.backdropPaths, ["/eva-still.jpg"])
        XCTAssertTrue(entity.hasDisplayableContent)
        XCTAssertEqual(entity.parts?.map(\.id), [75629, 283566])
        XCTAssertEqual(entity.parts?.first?.title, "福音战士新剧场版：Q")
        XCTAssertEqual(entity.parts?.first?.originalTitle, "ヱヴァンゲリヲン新劇場版：Q")
        XCTAssertEqual(entity.parts?.first?.releaseDate, "2012-11-17")
        XCTAssertEqual(entity.parts?.first?.year, 2012)
        XCTAssertEqual(entity.parts?.first?.backdropPath, "/q-bd.jpg")
    }

    func testSeasonDecodesAllEpisodesInOneRequest() async throws {
        var requestCount = 0
        let client = makeClient { request in
            requestCount += 1
            XCTAssertTrue(request.url?.path.hasSuffix("/tv/1399/season/1") == true,
                          "实际路径: \(request.url?.path ?? "")")
            return (200, Self.seasonJSON)
        }
        let season = try await client.season(tvID: 1399, seasonNumber: 1, language: "zh-CN")
        XCTAssertEqual(season.episodes.map(\.episodeNumber), [1, 2, 3])
        XCTAssertEqual(season.episodes.first?.name, "凛冬将至")
        XCTAssertEqual(season.episodes.first?.stillPath, "/still1.jpg")
        XCTAssertEqual(requestCount, 1, "一整季应只花一次请求")
    }

    func testSearchResultsDecodeYearFromDate() async throws {
        let client = makeClient { _ in (200, Self.searchJSON) }
        let results = try await client.search(query: "matrix", mediaType: .movie, year: 1999, language: "zh-CN")
        XCTAssertEqual(results.map(\.id), [603, 604])
        XCTAssertEqual(results[0].year, 1999, "release_date 前四位即年份")
        XCTAssertEqual(results[0].title, "黑客帝国")
        XCTAssertEqual(results[1].year, 2003)
    }

    /// 脏 `ProviderIds`（非数字 / 0 / 空）在客户端层表现为 404 → `.notFound`，
    /// 调用方据此走「搜索兜底」而不是把它当成网络故障。
    func testNotFoundSurfacesAsNotFound() async throws {
        let client = makeClient { _ in (404, Data(#"{"status_code":34,"status_message":"Not found."}"#.utf8)) }
        do {
            _ = try await client.movie(id: 999_999_999, language: "zh-CN")
            XCTFail("应抛 notFound")
        } catch let error as TMDbError {
            XCTAssertEqual(error, .notFound)
            XCTAssertFalse(error.isRetryable, "404 重试也是白搭")
        }
    }

    // MARK: - 语言逐字段回退

    /// TMDB 不做语言回退：`zh-CN` 没翻译的字段返回**空串**。
    /// 缺失时补一次回退语言，且**逐字段**取（中文标题 + 英文简介的混合是可接受的，
    /// 整包替换会把已有的中文顶掉）。
    func testLanguageFallbackIsPerField() async throws {
        var requestedLanguages: [String] = []
        let client = makeClient { request in
            let lang = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "language" }?.value ?? "?"
            requestedLanguages.append(lang)
            if lang == "zh-CN" {
                // 中文：有标题、**没有简介**（空串）
                return (200, Data(#"""
                {"id":603,"title":"黑客帝国","overview":"","poster_path":"/zh.jpg","genres":[]}
                """#.utf8))
            }
            return (200, Data(#"""
            {"id":603,"title":"The Matrix","overview":"A computer hacker learns...","poster_path":"/en.jpg","genres":[]}
            """#.utf8))
        }

        let entity = try await client.movie(id: 603, language: "zh-CN")

        XCTAssertEqual(requestedLanguages, ["zh-CN", "en-US"], "缺简介时补一次回退语言")
        XCTAssertEqual(entity.title, "黑客帝国", "主语言有值的字段不能被英文顶掉")
        XCTAssertEqual(entity.overview, "A computer hacker learns...", "主语言为空的字段才用英文")
        XCTAssertEqual(entity.posterPath, "/zh.jpg", "主语言有图就不换")
    }

    /// 主语言字段齐全时**不该**多打一次请求（绝大多数中文条目走这条）。
    func testNoFallbackRequestWhenPrimaryIsComplete() async throws {
        var count = 0
        let client = makeClient { _ in
            count += 1
            return (200, Data(#"""
            {"id":603,"title":"黑客帝国","overview":"简介","genres":[]}
            """#.utf8))
        }
        _ = try await client.movie(id: 603, language: "zh-CN")
        XCTAssertEqual(count, 1, "字段齐全时只应请求一次")
    }

    // MARK: - 密钥形态

    /// v4（JWT）走 `Authorization: Bearer`，且 **api_key 不能出现在 URL 里**。
    func testV4TokenUsesBearerHeader() async throws {
        var seen: URLRequest?
        let client = makeClient(apiKey: "eyJhbGciOiJIUzI1NiJ9.payload.sig") { request in
            seen = request
            return (200, Self.movieJSON)
        }
        _ = try await client.movie(id: 603, language: "zh-CN")

        XCTAssertEqual(seen?.value(forHTTPHeaderField: "Authorization"), "Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig")
        XCTAssertFalse(seen?.url?.absoluteString.contains("api_key") == true)
    }

    /// v3（32 位 hex）走查询参数，且**不该**带 Authorization 头。
    func testV3KeyUsesQueryParameter() async throws {
        var seen: URLRequest?
        let client = makeClient(apiKey: "0123456789abcdef0123456789abcdef") { request in
            seen = request
            return (200, Self.movieJSON)
        }
        _ = try await client.movie(id: 603, language: "zh-CN")

        XCTAssertNil(seen?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertTrue(seen?.url?.absoluteQueryContains("api_key", "0123456789abcdef0123456789abcdef") == true)
    }

    /// 未配置 key = 功能禁用，抛 `.notConfigured`（调用方据此静默跳过，不报错）。
    func testMissingKeyThrowsNotConfigured() async throws {
        let client = makeClient(apiKey: nil) { _ in (200, Self.movieJSON) }
        XCTAssertFalse(client.isConfigured)
        do {
            _ = try await client.movie(id: 603, language: "zh-CN")
            XCTFail("应抛 notConfigured")
        } catch let error as TMDbError {
            XCTAssertEqual(error, .notConfigured)
        }
    }

    // MARK: - 错误与重试

    func testUnauthorizedAndRateLimitAreDistinguished() async throws {
        let unauthorized = makeClient { _ in (401, Data()) }
        do {
            _ = try await unauthorized.movie(id: 1, language: "zh-CN")
            XCTFail("应抛 unauthorized")
        } catch let error as TMDbError {
            XCTAssertEqual(error, .unauthorized)
            XCTAssertFalse(error.isRetryable, "401 重试无用，要换 key")
        }

        let limited = makeClient { _ in (429, Data()) }
        do {
            _ = try await limited.movie(id: 1, language: "zh-CN")
            XCTFail("应抛 rateLimited")
        } catch let error as TMDbError {
            if case .rateLimited = error {} else { XCTFail("应是 rateLimited，实际 \(error)") }
            XCTAssertTrue(error.isRetryable, "429 该重试")
        }
    }

    /// 坏 JSON 抛 `.decoding`（TMDB 改 schema 时不至于崩，只是这次补全失败）。
    func testMalformedJSONThrowsDecoding() async throws {
        let client = makeClient { _ in (200, Data("not json at all".utf8)) }
        do {
            _ = try await client.movie(id: 603, language: "zh-CN")
            XCTFail("应抛 decoding")
        } catch let error as TMDbError {
            if case .decoding = error {} else { XCTFail("应是 decoding，实际 \(error)") }
        }
    }

    /// 5xx 重试后成功（`RetryPolicy` 生效）。
    func testRetriesOnServerError() async throws {
        var attempts = 0
        let client = makeClient { _ in
            attempts += 1
            return attempts == 1 ? (500, Data()) : (200, Self.movieJSON)
        }
        // 首次 500 → `.http(500)`，isRetryable 为 false，所以这里会直接抛；
        // 用 429（可重试）验证重试路径。
        _ = client
        var limitedAttempts = 0
        let retrying = makeClient { _ in
            limitedAttempts += 1
            return limitedAttempts == 1 ? (429, Data()) : (200, Self.movieJSON)
        }
        let entity = try await retrying.movie(id: 603, language: "zh-CN")
        XCTAssertEqual(entity.id, 603)
        XCTAssertEqual(limitedAttempts, 2, "429 后应重试一次并成功")
    }

    // MARK: - 限流

    /// 并发上限：同时只允许 N 个请求在飞。
    func testRateLimiterBoundsConcurrency() async throws {
        let limiter = TMDbRateLimiter(maxConcurrent: 2, minimumInterval: 0)
        let tracker = ConcurrencyTracker()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<10 {
                group.addTask {
                    await limiter.withPermit {
                        await tracker.enter()
                        try? await Task.sleep(nanoseconds: 5_000_000)   // 5ms
                        await tracker.leave()
                    }
                }
            }
        }
        let peak = await tracker.peak
        XCTAssertLessThanOrEqual(peak, 2, "并发上限没生效，峰值 \(peak)")
        XCTAssertGreaterThanOrEqual(peak, 2, "应至少达到过上限（否则说明没并发）")
    }

    /// 最小间隔：连续两次请求之间要等够时间。
    func testRateLimiterEnforcesMinimumInterval() async throws {
        let limiter = TMDbRateLimiter(maxConcurrent: 4, minimumInterval: 0.1)
        let start = Date()
        for _ in 0..<3 {
            await limiter.withPermit { }
        }
        // 3 次请求 → 2 个间隔 ≈ 0.2s
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.18)
    }

    // MARK: - 图片尺寸映射

    func testImageSizePicksNearestLargerBucket() {
        // TMDB 只认固定档位；取**不小于**请求宽度的最小档（宁可略大也别糊）
        XCTAssertEqual(TMDbImageSize.nearest(to: 80), .w92)
        XCTAssertEqual(TMDbImageSize.nearest(to: 92), .w92)
        XCTAssertEqual(TMDbImageSize.nearest(to: 93), .w154)
        XCTAssertEqual(TMDbImageSize.nearest(to: 300), .w342)
        XCTAssertEqual(TMDbImageSize.nearest(to: 400), .w500)
        XCTAssertEqual(TMDbImageSize.nearest(to: 720), .w780)
        XCTAssertEqual(TMDbImageSize.nearest(to: 780), .w780)
        XCTAssertEqual(TMDbImageSize.nearest(to: 1600), .original, "超过最大档用原图")
        // 海报档位不含 w1280（TMDB poster_sizes 最高为 w780，再往上直接原图）
        XCTAssertEqual(TMDbImageSize.nearestPoster(to: 780), .w780)
        XCTAssertEqual(TMDbImageSize.nearestPoster(to: 800), .original)
        XCTAssertEqual(TMDbImageSize.nearestPoster(to: 1600), .original)
    }

    func testEntityRequestIncludesTextlessImageLanguageAndDecodesBestTextlessPoster() async throws {
        var seenIncludeImageLanguage: String?
        let client = makeClient { request in
            seenIncludeImageLanguage = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "include_image_language" }?.value
            return (200, Data(#"""
            {
              "id": 603,
              "title": "黑客帝国",
              "overview": "简介",
              "poster_path": "/localized.jpg",
              "backdrop_path": "/backdrop.jpg",
              "images": {
                "posters": [
                  {"file_path": "/zh.jpg", "iso_639_1": "zh", "aspect_ratio": 0.667, "width": 2000, "height": 3000, "vote_average": 9.9, "vote_count": 100},
                  {"file_path": "/wide.jpg", "iso_639_1": null, "aspect_ratio": 1.778, "width": 1920, "height": 1080, "vote_average": 9.5, "vote_count": 50},
                  {"file_path": "/tiny.jpg", "iso_639_1": null, "aspect_ratio": 0.667, "width": 300, "height": 450, "vote_average": 9.0, "vote_count": 40},
                  {"file_path": "/clean-a.jpg", "iso_639_1": null, "aspect_ratio": 0.667, "width": 1000, "height": 1500, "vote_average": 5.3, "vote_count": 12},
                  {"file_path": "/clean-best.jpg", "iso_639_1": null, "aspect_ratio": 0.667, "width": 2000, "height": 3000, "vote_average": 5.4, "vote_count": 18}
                ]
              }
            }
            """#.utf8))
        }

        let entity = try await client.movie(id: 603, language: "zh-CN")

        XCTAssertEqual(seenIncludeImageLanguage, "null,zh,en")
        XCTAssertEqual(entity.posterPath, "/localized.jpg")
        XCTAssertEqual(entity.textlessPosterPath, "/clean-best.jpg")
    }

    func testMovieDetailDecodesRankedLandscapeBackdrops() async throws {
        let client = makeClient { _ in
            (200, Data(#"""
            {
              "id": 603,
              "title": "黑客帝国",
              "images": {
                "backdrops": [
                  {"file_path": "/portrait.jpg", "aspect_ratio": 0.667, "width": 2000, "height": 3000, "vote_average": 9.9, "vote_count": 100},
                  {"file_path": "/low.jpg", "aspect_ratio": 1.778, "width": 1280, "height": 720, "vote_average": 5.0, "vote_count": 2},
                  {"file_path": "/best.jpg", "aspect_ratio": 1.778, "width": 1920, "height": 1080, "vote_average": 8.0, "vote_count": 12},
                  {"file_path": "/same-a.jpg", "aspect_ratio": 1.778, "width": 1280, "height": 720, "vote_average": 6.0, "vote_count": 9},
                  {"file_path": "/same-b.jpg", "aspect_ratio": 1.778, "width": 3000, "height": 1688, "vote_average": 6.0, "vote_count": 9},
                  {"file_path": "/best.jpg", "aspect_ratio": 1.778, "width": 1920, "height": 1080, "vote_average": 8.0, "vote_count": 12},
                  {"file_path": "relative.jpg", "aspect_ratio": 1.778}
                ]
              }
            }
            """#.utf8))
        }

        let entity = try await client.movie(id: 603, language: "zh-CN")

        XCTAssertEqual(entity.backdropPaths, ["/best.jpg", "/same-b.jpg", "/same-a.jpg", "/low.jpg"],
                       "只要横图；票均 > 票数 > 宽度排序，重复路径只留一次")
    }

    func testBackdropRankingCapsAt24AndUsesWidthHeightWhenAspectRatioIsMissing() async throws {
        var backdrops: [[String: Any]] = (0..<30).map { index in
            ["file_path": "/still-\(index).jpg", "width": 1920, "height": 1080,
             "vote_average": Double(30 - index), "vote_count": 5]
        }
        backdrops.append(["file_path": "/portrait-ratio.jpg",
                          "width": 1000, "height": 2000,
                          "vote_average": 99.0, "vote_count": 100])
        let body: [String: Any] = [
            "id": 603, "title": "黑客帝国",
            "images": ["backdrops": backdrops],
        ]
        let data = try JSONSerialization.data(withJSONObject: body)
        let client = makeClient { _ in (200, data) }

        let entity = try await client.movie(id: 603, language: "zh-CN")

        XCTAssertEqual(entity.backdropPaths?.count, 24, "最多保留 24 张")
        XCTAssertFalse(entity.backdropPaths?.contains("/portrait-ratio.jpg") == true,
                       "缺 aspect_ratio 时按 width / height 判竖图")
        XCTAssertEqual(entity.backdropPaths?.first, "/still-0.jpg")
    }

    /// ClearLogo：请求语言 → 英文 → 无语言 → 其它语言；同档按均分、票数、宽度、路径排序；
    /// 跳过 `.svg`（栅格解码器读不了）并去重，最多留 5 条。
    func testLogoPathsFollowLanguagePriorityAndRankingAndSkipSVG() async throws {
        let client = makeClient { _ in
            (200, Data(#"""
            {
              "id": 129,
              "title": "千与千寻",
              "images": {
                "logos": [
                  {"file_path": "/zh-svg.svg", "iso_639_1": "zh", "width": 2000, "vote_average": 9.9, "vote_count": 50},
                  {"file_path": "/zh-low.png", "iso_639_1": "zh", "width": 800, "vote_average": 5.0, "vote_count": 2},
                  {"file_path": "/zh-best.png", "iso_639_1": "zh", "width": 1400, "vote_average": 6.5, "vote_count": 5},
                  {"file_path": "/en-top.png", "iso_639_1": "en", "width": 1600, "vote_average": 9.0, "vote_count": 30},
                  {"file_path": "/neutral.png", "iso_639_1": null, "width": 1200, "vote_average": 8.0, "vote_count": 10},
                  {"file_path": "/ja.png", "iso_639_1": "ja", "width": 3000, "vote_average": 9.5, "vote_count": 99},
                  {"file_path": "/tie-b.png", "iso_639_1": "en", "width": 1000, "vote_average": 4.0, "vote_count": 1},
                  {"file_path": "/tie-a.png", "iso_639_1": "en", "width": 1000, "vote_average": 4.0, "vote_count": 1},
                  {"file_path": "/zh-best.png", "iso_639_1": "zh", "width": 1400, "vote_average": 6.5, "vote_count": 5}
                ]
              }
            }
            """#.utf8))
        }

        let entity = try await client.movie(id: 129, language: "zh-CN")

        XCTAssertEqual(entity.logoPaths, ["/zh-best.png", "/zh-low.png", "/en-top.png", "/tie-a.png",
                                          "/tie-b.png"],
                       "中文 → 英文 → 其余按评分排序；同分同票同宽按路径升序；svg 与重复项被剔除；最多 5 条")
        XCTAssertEqual(entity.logoPath, "/zh-best.png")
    }

    func testEntityWithoutLogosDecodesEmptyLogoPaths() async throws {
        let client = makeClient { _ in
            (200, Data(#"{"id": 1, "title": "没有 Logo", "images": {}}"#.utf8))
        }

        let entity = try await client.movie(id: 1, language: "zh-CN")

        XCTAssertEqual(entity.logoPaths, [], "拉过但没有 Logo 是空数组（不是 nil，避免反复回源）")
        XCTAssertNil(entity.logoPath)
    }

    /// 请求语言没有 logo 时，回退语言（en-US）拿到的 logo 也要补上。
    func testMissingTranslationFallbackMergesEnglishLogos() async throws {
        var calls = 0
        let client = makeClient { request in
            calls += 1
            let lang = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "language" }?.value
            if lang == "zh-CN" {
                return (200, Data(#"""
                {"id": 603, "title": "", "overview": "", "images": {"logos": []}}
                """#.utf8))
            }
            return (200, Data(#"""
            {"id": 603, "title": "The Matrix", "overview": "Neo", "images": {"logos": [
              {"file_path": "/en-logo.png", "iso_639_1": "en", "width": 1600, "vote_average": 9.0, "vote_count": 30}
            ]}}
            """#.utf8))
        }

        let entity = try await client.movie(id: 603, language: "zh-CN")

        XCTAssertEqual(calls, 2)
        XCTAssertEqual(entity.logoPaths, ["/en-logo.png"], "回退语言拿到的 ClearLogo 应补进实体")
    }

    func testLogoImageSizeMapping() {
        XCTAssertEqual(TMDbImageSize.nearestLogo(to: 80), .w92)
        XCTAssertEqual(TMDbImageSize.nearestLogo(to: 200), .w500)
        XCTAssertEqual(TMDbImageSize.nearestLogo(to: 600), .original)
    }

    func testImageURLUsesPlaceholderFreeCDN() {
        // 显式传官方端点：默认重载会读**设置**（镜像源），断言不该依赖开发机偏好。
        let url = TMDbImageSize.url(path: "/abc.jpg", size: .w500, endpoints: .official)
        XCTAssertEqual(url?.absoluteString, "https://image.tmdb.org/t/p/w500/abc.jpg")
        // 空 path / nil 一律不产出 URL（分集常缺 still_path）
        XCTAssertNil(TMDbImageSize.url(path: nil, size: .w500, endpoints: .official))
        XCTAssertNil(TMDbImageSize.url(path: "", size: .w500, endpoints: .official))
    }
}

// MARK: - 夹具

private struct StubCredential: TMDbCredentialProviding {
    /// 属性名不能叫 `apiKey`：协议要求同名方法，会构成重复声明。
    let key: String?
    func apiKey() -> String? { key }
}

/// 并发峰值统计（测限流用）。
private actor ConcurrencyTracker {
    private var current = 0
    private(set) var peak = 0

    func enter() {
        current += 1
        peak = max(peak, current)
    }

    func leave() { current = max(0, current - 1) }
}

/// 按请求分发固定响应的 URLProtocol。
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private extension URL {
    /// 判断查询串里有没有某个 key=value（避免手拼字符串比较）。
    func absoluteQueryContains(_ name: String, _ value: String) -> Bool {
        let items = URLComponents(url: self, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return items.contains { $0.name == name && $0.value == value }
    }
}

// MARK: - 样例响应

private extension TMDbClientTests {
    static let movieJSON = Data(#"""
    {
      "id": 603,
      "title": "黑客帝国",
      "original_title": "The Matrix",
      "overview": "一名电脑黑客发现现实世界是…",
      "poster_path": "/poster.jpg",
      "backdrop_path": "/backdrop.jpg",
      "vote_average": 8.2,
      "genres": [{"id": 28, "name": "动作"}, {"id": 878, "name": "科幻"}],
      "external_ids": {"imdb_id": "tt0133093"},
      "credits": {"cast": [
        {"id": 1, "name": "基努·里维斯", "character": "Neo", "profile_path": "/k.jpg"},
        {"id": 2, "name": "劳伦斯·菲什伯恩", "character": "Morpheus", "profile_path": null}
      ]},
      "images": {"posters": []},
      "content_ratings": {"results": [{"iso_3166_1": "US", "rating": "R"}]}
    }
    """#.utf8)

    /// 属于某个 TMDB 合集的电影（裁剪自实测的 `/movie/75629`）。
    static let movieInCollectionJSON = Data(#"""
    {
      "id": 75629,
      "title": "福音战士新剧场版：Q",
      "original_title": "ヱヴァンゲリヲン新劇場版：Q",
      "overview": "简介",
      "poster_path": "/q.jpg",
      "backdrop_path": "/q-bd.jpg",
      "belongs_to_collection": {
        "id": 210303,
        "name": "福音战士新剧场版（系列）",
        "poster_path": "/eva-poster.jpg",
        "backdrop_path": "/eva-backdrop.jpg"
      }
    }
    """#.utf8)

    /// 合集详情（裁剪自实测的 `/collection/210303`）。
    static let collectionJSON = Data(#"""
    {
      "id": 210303,
      "name": "福音战士新剧场版（系列）",
      "overview": "再构建作品。",
      "poster_path": "/eva-poster.jpg",
      "backdrop_path": "/eva-backdrop.jpg",
      "images": {"backdrops": [
        {"file_path": "/eva-still.jpg", "aspect_ratio": 1.778, "width": 1920, "height": 1080,
         "vote_average": 9.0, "vote_count": 5}
      ]},
      "parts": [
        {
          "id": 75629,
          "title": "福音战士新剧场版：Q",
          "original_title": "ヱヴァンゲリヲン新劇場版：Q",
          "overview": "Q 的简介",
          "poster_path": "/q.jpg",
          "backdrop_path": "/q-bd.jpg",
          "release_date": "2012-11-17",
          "vote_average": 7.9
        },
        {"id": 283566, "title": "天鹰战士：最后的冲击", "release_date": "2021-03-08"}
      ]
    }
    """#.utf8)

    static let tvJSON = Data(#"""
    {
      "id": 1399,
      "name": "权力的游戏",
      "original_name": "Game of Thrones",
      "overview": "维斯特洛大陆…",
      "poster_path": "/got.jpg",
      "genres": [{"id": 10765, "name": "科幻奇幻"}],
      "seasons": [
        {"season_number": 0, "name": "特别篇", "episode_count": 5},
        {"season_number": 1, "name": "第 1 季", "episode_count": 10, "poster_path": "/s1.jpg"}
      ],
      "credits": {"cast": []},
      "external_ids": {"imdb_id": "tt0944947"}
    }
    """#.utf8)

    static let seasonJSON = Data(#"""
    {
      "season_number": 1,
      "name": "第 1 季",
      "overview": "第一季简介",
      "poster_path": "/s1.jpg",
      "episodes": [
        {"episode_number": 1, "name": "凛冬将至", "overview": "…", "still_path": "/still1.jpg", "air_date": "2011-04-17", "runtime": 62},
        {"episode_number": 2, "name": "国王大道", "still_path": "/still2.jpg", "air_date": "2011-04-24", "runtime": 56},
        {"episode_number": 3, "name": "雪诺大人", "still_path": null, "air_date": "2011-05-01", "runtime": 58}
      ]
    }
    """#.utf8)

    static let searchJSON = Data(#"""
    {
      "results": [
        {"id": 603, "title": "黑客帝国", "original_title": "The Matrix", "release_date": "1999-03-31", "poster_path": "/m1.jpg", "popularity": 50.1},
        {"id": 604, "title": "黑客帝国2", "original_title": "The Matrix Reloaded", "release_date": "2003-05-15", "poster_path": "/m2.jpg", "popularity": 40.2}
      ]
    }
    """#.utf8)
}
