import CoreModel
import Foundation
import JellyfinKit
import MetadataKit
@testable import OcPlayer
import XCTest

/// 未入库选项的 TMDB 补全查看与主按钮（MoviePilot 搜索下载 / 未入库不可交互）回归测试。
@MainActor
final class UncollectedDetailTests: XCTestCase {

    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UncollectedDetail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "UncollectedDetail-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
    }

    private func makeApp(
        tmdbConfigured: Bool,
        seed: (MetadataStore, TenantID) async throws -> Void = { _, _ in }
    ) async throws -> (AppModel, StubMediaServer, MetadataStore) {
        if tmdbConfigured {
            defaults.set("0123456789abcdef0123456789abcdef",
                         forKey: TMDbCredentialStore.defaultsKey)
        }
        let app = AppModel(
            tmdb: TMDbCoordinator(defaults: try XCTUnwrap(defaults)),
            preferences: try XCTUnwrap(defaults))
        app.metadata.setup(directory: directory)
        let ready = await app.metadata.waitUntilReady()
        XCTAssertTrue(ready, "临时目录建库应成功")
        let store = try XCTUnwrap(app.metadata.activeStore)
        app.tmdb.attach(store: store)
        let stub = StubMediaServer()
        try await seed(store, TenantID(profile: stub.profile))
        app.phase = .ready
        app.server = stub
        app.sessionGeneration = 1
        return (app, stub, store)
    }

    // MARK: - 未入库同系列电影：TMDB 补全详情 + 主按钮状态

    func testUncollectedMovieLoadsTMDBDetailsWithoutServerCallsAndResolvesLocalCollectionMembers() async throws {
        let pastMovie = MediaItem(id: "movie-past", name: "过去篇", kind: .movie, year: 2015, tmdbID: "1001")
        let futurePart = TMDbCollectionPart(
            id: 1002,
            title: "未来篇",
            originalTitle: "MIRAI-HEN",
            overview: "合集里的简短简介",
            backdropPath: "/future-backdrop.jpg",
            releaseDate: "2015-04-25",
            voteAverage: 7.9
        )

        let (app, stub, store) = try await makeApp(tmdbConfigured: true) { store, tenant in
            try await store.saveItems([pastMovie], tenant: tenant)
            try await store.saveTMDbLink(
                itemID: pastMovie.id, entityKey: .movie(1001),
                source: .providerID, confidence: 1, tenant: tenant)
            try await store.saveTMDbPayload(
                .entity(TMDbEntity(
                    id: 1002,
                    mediaType: .movie,
                    title: "未来篇",
                    originalTitle: "MIRAI-HEN",
                    releaseDate: "2015-04-25",
                    overview: "来自 TMDB 电影详情的完整简介",
                    posterPath: "/future-poster.jpg",
                    backdropPath: "/future-backdrop.jpg",
                    backdropPaths: ["/still-1.jpg", "/still-2.jpg"],
                    voteAverage: 8.2,
                    genres: ["动画", "奇幻"],
                    cast: [CastMember(id: 77, name: "种田梨沙", character: "栗山未来", profilePath: "/cast.jpg")],
                    contentRating: "PG-13",
                    collectionID: 500
                )),
                key: .movie(1002), language: "zh-CN", lifetime: 3600)
            try await store.saveTMDbPayload(
                .entity(TMDbEntity(
                    id: 500,
                    mediaType: .collection,
                    title: "境界的彼方剧场版系列",
                    backdropPaths: [],
                    parts: [
                        TMDbCollectionPart(id: 1001, title: "过去篇", releaseDate: "2015-03-14"),
                        futurePart,
                    ]
                )),
                key: .collection(500), language: "zh-CN", lifetime: 3600)
        }

        let uncollected = MediaItem.tmdbUncollectedMovie(from: futurePart)
        XCTAssertTrue(uncollected.isUncollectedTMDBItem)
        XCTAssertEqual(uncollected.uncollectedTMDBMovieID, 1002)
        XCTAssertNil(app.prefetchDetail(for: uncollected), "未入库电影不应发起服务端详情预取")

        let model = DetailViewModel(item: uncollected)
        model.attach(app)
        await model.load()

        XCTAssertTrue(model.isUncollectedItem)
        XCTAssertTrue(model.isViewingUncollectedContent)
        XCTAssertNil(model.playableItem, "未入库电影绝不能变成可播条目")
        XCTAssertEqual(model.displayName, "未来篇")
        XCTAssertEqual(model.shown.originalTitle, "MIRAI-HEN")
        XCTAssertEqual(model.shown.year, 2015)
        XCTAssertEqual(model.displayOverview, "来自 TMDB 电影详情的完整简介")
        XCTAssertEqual(model.displayGenres, ["动画", "奇幻"])
        XCTAssertEqual(model.displayRating, 8.2)
        XCTAssertEqual(model.shown.officialRating, "PG-13")
        XCTAssertEqual(model.displayCast.map(\.name), ["种田梨沙"])
        XCTAssertEqual(model.stillPaths, ["/still-1.jpg", "/still-2.jpg"])

        XCTAssertTrue(model.hasMovieCollection)
        XCTAssertEqual(model.selectedMovieCollectionEntryID, "tmdb:1002")
        XCTAssertEqual(model.movieCollectionEntries.count, 2)
        XCTAssertEqual(model.movieCollectionEntries[0].item?.id, "movie-past",
                       "同系列里的已入库电影必须仍可切回本地条目")
        XCTAssertNil(model.movieCollectionEntries[1].item,
                     "当前查看的未入库电影不能误当成已入库本地条目")

        XCTAssertEqual(stub.callCount("item"), 0, "未入库电影不向媒体服务器请求详情")
        XCTAssertEqual(stub.callCount("chapters"), 0, "未入库电影不向媒体服务器请求章节")
        let linkedCount = try await store.tmdbLinkCount(tenant: TenantID(profile: stub.profile))
        XCTAssertEqual(linkedCount, 1, "查看未入库 TMDB 电影不应写入 tmdb_link")

        // 主按钮随 MoviePilot 开关与登录态切换
        XCTAssertEqual(
            model.primaryAction(moviePilotEnabled: true, moviePilotAuthenticated: true),
            .searchMoviePilot(query: "未来篇")
        )
        XCTAssertEqual(
            model.primaryAction(moviePilotEnabled: false, moviePilotAuthenticated: true),
            .notInLibrary
        )
        XCTAssertEqual(
            model.primaryAction(moviePilotEnabled: true, moviePilotAuthenticated: false),
            .notInLibrary
        )
    }

    // MARK: - 未入库剧集分集：受 TMDB API Key 门控 + 切换主按钮

    func testUncollectedEpisodeSelectionRequiresTMDBKey() async throws {
        let series = MediaItem(id: "series-1", name: "某番", kind: .series)
        let season1 = MediaItem(id: "season-1", name: "第 1 季", kind: .season,
                                seriesID: "series-1", seasonNumber: 1)
        let ep1 = MediaItem(id: "ep-1", name: "第 1 集", kind: .episode,
                            seriesID: "series-1", seasonID: "season-1",
                            seasonNumber: 1, episodeNumber: 1)
        let candidate2 = EpisodeCandidate(number: 2, title: "未入库的第 2 集", overview: "第 2 集简介")

        // 未配置 TMDB Key：Bangumi 兜底占位不可选中
        let (appNoKey, stubNoKey, _) = try await makeApp(tmdbConfigured: false)
        stubNoKey.itemResult = .success(series)
        stubNoKey.seasonsResult = .success([season1])
        stubNoKey.episodesResult = .success([ep1])

        let modelNoKey = DetailViewModel(item: series)
        modelNoKey.attach(appNoKey)
        await modelNoKey.load()
        modelNoKey.acceptBangumiCandidates([
            EpisodeCandidate(number: 1, title: "第 1 集"),
            candidate2,
        ])

        XCTAssertFalse(modelNoKey.canInspectUncollectedItems)
        let placeholderNoKey = try XCTUnwrap(modelNoKey.episodeSlots.last?.placeholder)
        modelNoKey.selectPlaceholder(placeholderNoKey)
        XCTAssertEqual(modelNoKey.selectedEpisodeID, "ep-1", "未配置 TMDB Key 时不能选中未入库占位")
        XCTAssertEqual(
            modelNoKey.primaryAction(moviePilotEnabled: true, moviePilotAuthenticated: true),
            .play(label: "播放", progress: nil, isResume: false)
        )

        // 已配置 TMDB Key：可选中未入库分集查看，主按钮变为 MoviePilot 搜索下载或不可交互的「未入库」
        let (appWithKey, stubWithKey, _) = try await makeApp(tmdbConfigured: true) { store, tenant in
            try await store.saveTMDbLink(
                itemID: "series-1", entityKey: .tv(200),
                source: .providerID, confidence: 1, tenant: tenant)
            try await store.saveTMDbPayload(
                .entity(TMDbEntity(id: 200, mediaType: .tv, title: "某番", backdropPaths: [])),
                key: .tv(200), language: "zh-CN", lifetime: 3600)
            try await store.saveTMDbPayload(
                .season(TMDbSeason(
                    seasonNumber: 1,
                    name: "第 1 季",
                    episodes: [
                        EpisodeEntry(episodeNumber: 1, name: "第一话"),
                        EpisodeEntry(episodeNumber: 2, name: "未入库第二话", overview: "TMDB 补全的第二话简介"),
                    ]
                )),
                key: .season(tvID: 200, number: 1), language: "zh-CN", lifetime: 3600)
        }
        stubWithKey.itemResult = .success(series)
        stubWithKey.seasonsResult = .success([season1])
        stubWithKey.episodesResult = .success([ep1])

        let modelWithKey = DetailViewModel(item: series)
        modelWithKey.attach(appWithKey)
        await modelWithKey.load()

        XCTAssertTrue(modelWithKey.canInspectUncollectedItems)
        let placeholderWithKey = try XCTUnwrap(modelWithKey.episodeSlots.last?.placeholder)
        XCTAssertEqual(placeholderWithKey.number, 2)
        modelWithKey.selectPlaceholder(placeholderWithKey)

        XCTAssertEqual(modelWithKey.selectedEpisodeID, "placeholder.s1.e2")
        XCTAssertNil(modelWithKey.selectedEpisode)
        XCTAssertEqual(modelWithKey.selectedEpisodePlaceholder?.overview, "TMDB 补全的第二话简介")
        XCTAssertNil(modelWithKey.playableItem)
        XCTAssertTrue(modelWithKey.isViewingUncollectedContent)
        XCTAssertEqual(
            modelWithKey.primaryAction(moviePilotEnabled: true, moviePilotAuthenticated: true),
            .searchMoviePilot(query: "某番")
        )
        XCTAssertEqual(
            modelWithKey.primaryAction(moviePilotEnabled: false, moviePilotAuthenticated: true),
            .notInLibrary
        )

        // 切回已入库第 1 集恢复正常播放按钮
        modelWithKey.selectEpisode(ep1)
        XCTAssertEqual(modelWithKey.playableItem?.id, "ep-1")
        XCTAssertFalse(modelWithKey.isViewingUncollectedContent)
        XCTAssertEqual(
            modelWithKey.primaryAction(moviePilotEnabled: true, moviePilotAuthenticated: true),
            .play(label: "播放", progress: nil, isResume: false)
        )
    }

    // MARK: - 未入库 TMDB 季

    func testUncollectedTMDBSeasonAppearsInDisplaySeasonsAndLoadsPlaceholders() async throws {
        let series = MediaItem(id: "series-2", name: "续作番", kind: .series, tmdbID: "300")
        let season1 = MediaItem(id: "season-1", name: "第 1 季", kind: .season,
                                seriesID: "series-2", seasonNumber: 1)
        let ep1 = MediaItem(id: "ep-1", name: "第 1 集", kind: .episode,
                            seriesID: "series-2", seasonID: "season-1",
                            seasonNumber: 1, episodeNumber: 1)

        let (app, stub, _) = try await makeApp(tmdbConfigured: true) { store, tenant in
            try await store.saveTMDbLink(
                itemID: "series-2", entityKey: .tv(300),
                source: .providerID, confidence: 1, tenant: tenant)
            try await store.saveTMDbPayload(
                .entity(TMDbEntity(
                    id: 300,
                    mediaType: .tv,
                    title: "续作番",
                    backdropPaths: [],
                    seasons: [
                        SeasonSummary(seasonNumber: 0, name: "特别篇", episodeCount: 2),
                        SeasonSummary(seasonNumber: 1, name: "第 1 季", episodeCount: 12),
                        SeasonSummary(seasonNumber: 2, name: "第 2 季", overview: "第二季简介", episodeCount: 12),
                    ]
                )),
                key: .tv(300), language: "zh-CN", lifetime: 3600)
            try await store.saveTMDbPayload(
                .season(TMDbSeason(
                    seasonNumber: 1,
                    episodes: [EpisodeEntry(episodeNumber: 1, name: "S1E1")]
                )),
                key: .season(tvID: 300, number: 1), language: "zh-CN", lifetime: 3600)
            try await store.saveTMDbPayload(
                .season(TMDbSeason(
                    seasonNumber: 2,
                    name: "第 2 季",
                    overview: "第二季 TMDB 简介",
                    episodes: [
                        EpisodeEntry(episodeNumber: 1, name: "新篇章", overview: "第二季第 1 集简介"),
                        EpisodeEntry(episodeNumber: 2, name: "再会", overview: "第二季第 2 集简介"),
                    ]
                )),
                key: .season(tvID: 300, number: 2), language: "zh-CN", lifetime: 3600)
        }
        stub.itemResult = .success(series)
        stub.seasonsResult = .success([season1])
        stub.episodesResult = .success([ep1])

        let model = DetailViewModel(item: series)
        model.attach(app)
        await model.load()

        XCTAssertEqual(model.seasons.map(\.id), ["season-1"], "服务端 seasons 事实不变")
        XCTAssertEqual(model.displaySeasons.map(\.id), ["season-1", "tmdb:season:2"],
                       "跳过 season 0 特别篇，补入未入库的第 2 季")

        let episodesCallsBefore = stub.callCount("episodes")
        model.selectSeason("tmdb:season:2")
        await model.loadEpisodes()
        await model.loadSeasonOverlay()

        XCTAssertEqual(stub.callCount("episodes"), episodesCallsBefore,
                       "切到未入库季不应向媒体服务器请求分集")
        XCTAssertTrue(model.episodes.isEmpty)
        XCTAssertEqual(model.episodeSlots.count, 2)
        XCTAssertEqual(model.selectedEpisodeID, "placeholder.s2.e1",
                       "未入库季应自动选中首个占位分集")
        XCTAssertEqual(model.displayOverview, "第二季 TMDB 简介")
        XCTAssertTrue(model.isViewingUncollectedContent)
        XCTAssertEqual(
            model.primaryAction(moviePilotEnabled: true, moviePilotAuthenticated: true),
            .searchMoviePilot(query: "续作番")
        )
        XCTAssertEqual(
            model.primaryAction(moviePilotEnabled: false, moviePilotAuthenticated: false),
            .notInLibrary
        )
    }

    // MARK: - 未入库 ClearLogo / TMDB 演员无头像

    func testUncollectedMovieClearLogoUsesTMDBCDNCAndMissingCastPhotoNeverHitsServer() async throws {
        let part = TMDbCollectionPart(
            id: 1004,
            title: "未入库篇",
            originalTitle: "UNCOLLECTED",
            overview: "TMDB 简介",
            posterPath: "/poster.jpg",
            backdropPath: "/backdrop.jpg"
        )
        let (app, stub, _) = try await makeApp(tmdbConfigured: true) { store, tenant in
            try await store.saveTMDbPayload(
                .entity(TMDbEntity(
                    id: 1004,
                    mediaType: .movie,
                    title: "未入库篇",
                    overview: "TMDB 简介",
                    posterPath: "/poster.jpg",
                    logoPaths: ["/clear-logo.png"],
                    backdropPath: "/backdrop.jpg",
                    backdropPaths: [],
                    cast: [CastMember(id: 4554611, name: "无头像演员", character: "某人", profilePath: nil)]
                )),
                key: .movie(1004), language: "zh-CN", lifetime: 3600)
        }

        let item = MediaItem.tmdbUncollectedMovie(from: part)
        let model = DetailViewModel(item: item)
        model.attach(app)
        await model.load()

        XCTAssertEqual(model.tmdbOverlay?.logoPath, "/clear-logo.png",
                       "未入库电影加载 TMDB 详情后应带 ClearLogo 路径")
        let logo = model.logoTarget(maxWidth: 840)
        let expected = TMDbEndpointSettings().endpoints.imageURL(
            path: "/clear-logo.png", size: .original
        )?.absoluteString
        XCTAssertEqual(logo.url?.absoluteString, expected,
                       "未入库电影没有服务端 logo，应走 TMDB CDN 的 ClearLogo（840 超过最大档，取原图）")
        let logoAt500 = model.logoTarget(maxWidth: 400)
        XCTAssertEqual(logoAt500.url?.absoluteString,
                       TMDbEndpointSettings().endpoints.imageURL(path: "/clear-logo.png", size: .w500)?.absoluteString)
        XCTAssertNil(logo.authHeader, "TMDB CDN 不能带服务端鉴权头")
        XCTAssertNil(logo.cacheScope, "TMDB CDN 不能带服务端缓存作用域")

        let cast = model.displayCast
        XCTAssertEqual(cast.map(\.id), ["tmdb-4554611"])
        let avatar = model.castImageTarget(for: cast[0], width: 200)
        XCTAssertNil(avatar.url, "无 profilePath 的 TMDB 演员不能回落去请求服务端 /Items/tmdb-xxx/Images/Primary")
        XCTAssertNil(avatar.authHeader)
        XCTAssertEqual(stub.callCount("item"), 0, "未入库电影不向媒体服务器请求详情")
    }
}
