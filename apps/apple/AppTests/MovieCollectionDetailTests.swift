import CoreModel
import Foundation
import JellyfinKit
import MetadataKit
@testable import OcPlayer
import XCTest

/// 电影详情页的「同系列电影」轨道（TMDB 合集 → 本地电影）。
///
/// 真 AppModel + 真 SQLite + 替身服务器，全部离线。包内单测只证明合集 `parts`
/// 能解出来；这里证明详情页会把它们**映射成可播放的本地条目**，并且切电影时
/// 替换详情路由而不是往返回栈里一直压新页面。
@MainActor
final class MovieCollectionDetailTests: XCTestCase {

    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MovieCollectionDetail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "MovieCollectionDetail-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
    }

    private func makeApp(
        seed: (MetadataStore, TenantID) async throws -> Void = { _, _ in }
    ) async throws -> (AppModel, StubMediaServer, MetadataStore) {
        defaults.set("0123456789abcdef0123456789abcdef",
                     forKey: TMDbCredentialStore.defaultsKey)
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

    private func movie(
        id: String, name: String, tmdbID: String, positionSeconds: Double = 0
    ) -> MediaItem {
        MediaItem(
            id: id, name: name, kind: .movie, year: 2015,
            playState: MediaItem.PlayState(
                played: false, percentage: positionSeconds > 0 ? 0.6 : 0,
                positionSeconds: positionSeconds),
            tmdbID: tmdbID)
    }

    private let collectionTitle = "剧场版 境界的彼方 I'LL BE HERE"

    private func currentMovie() -> MediaItem {
        movie(id: "movie-past", name: "过去篇", tmdbID: "1001", positionSeconds: 2871)
    }

    private func nextMovie() -> MediaItem {
        movie(id: "movie-future", name: "未来篇", tmdbID: "1002")
    }

    /// 预置电影 1 的 TMDB 对应 / 合集归属，以及合集详情（parts 顺序即轨道顺序）。
    /// `linkSecond` 决定电影 2 是否已有 TMDB 对应（没有时走片库搜索兜底）。
    /// `saveSecondItem` 决定电影 2 是否真的在本地片库（false = 只存在于 TMDB）。
    private func seedCollection(
        store: MetadataStore, tenant: TenantID,
        linkSecond: Bool, saveSecondItem: Bool = true
    ) async throws {
        let first = currentMovie()
        let second = nextMovie()
        try await store.saveItems(saveSecondItem ? [first, second] : [first], tenant: tenant)
        try await store.saveTMDbLink(
            itemID: first.id, entityKey: .movie(1001),
            source: .providerID, confidence: 1, tenant: tenant)
        try await store.saveTMDbPayload(
            .entity(TMDbEntity(
                id: 1001, mediaType: .movie, title: "过去篇",
                backdropPaths: [], collectionID: 500)),
            key: .movie(1001), language: "zh-CN", lifetime: 3600)
        try await store.saveTMDbPayload(
            .entity(TMDbEntity(
                id: 500, mediaType: .collection, title: collectionTitle, backdropPaths: [],
                parts: [
                    TMDbCollectionPart(
                        id: 1001, title: "过去篇", overview: "过去的简介",
                        backdropPath: "/past-backdrop.jpg", releaseDate: "2015-03-14"),
                    TMDbCollectionPart(
                        id: 1002, title: "未来篇", overview: "未来的简介",
                        backdropPath: "/future-backdrop.jpg", releaseDate: "2015-04-25"),
                ])),
            key: .collection(500), language: "zh-CN", lifetime: 3600)
        if linkSecond {
            try await store.saveTMDbLink(
                itemID: second.id, entityKey: .movie(1002),
                source: .providerID, confidence: 1, tenant: tenant)
        }
    }

    // MARK: - 合集 → 本地条目

    func testMovieDetailLoadsSameCollectionMembersFromLinks() async throws {
        let (app, stub, _) = try await makeApp { store, tenant in
            try await self.seedCollection(store: store, tenant: tenant, linkSecond: true)
        }
        let item = currentMovie()
        stub.itemResult = .success(item)

        let model = DetailViewModel(item: item)
        model.attach(app)
        await model.load()

        XCTAssertTrue(model.hasMovieCollection, "合集里有两部本地电影，应出同系列轨道")
        XCTAssertEqual(model.movieCollectionSectionTitle, collectionTitle)
        XCTAssertEqual(model.movieCollectionEntries.compactMap { $0.item?.id },
                       ["movie-past", "movie-future"], "顺序跟 TMDB parts 一致")
        XCTAssertEqual(model.movieCollectionDisplayTitle(for: model.movieCollectionEntries[0]),
                       "过去篇")
        XCTAssertEqual(model.movieCollectionDisplayTitle(for: model.movieCollectionEntries[1]),
                       "未来篇")
        XCTAssertEqual(model.movieCollectionOverview(for: model.movieCollectionEntries[0]),
                       "过去的简介")
        XCTAssertEqual(
            model.movieCollectionEntries[1].item?.playState?.positionSeconds, 0,
            "另一部电影的观看进度要跟着本地条目走")

        let thumb = model.movieCollectionThumbTarget(
            for: model.movieCollectionEntries[1], width: 400)
        XCTAssertEqual(thumb.url?.absoluteString.contains("future-backdrop.jpg"), true)
        XCTAssertNil(thumb.authHeader, "TMDB 图免鉴权，不能带服务端凭证")
    }

    /// 没有 `tmdb_link` 但片库里确有这部电影：按 TMDB 标题搜片库、用 `tmdbID`
    /// 精确确认后仍应进入轨道。只按标题相同就入选会放进同名重拍片，是错的。
    func testMissingLinkFallsBackToExactTMDBIDSearch() async throws {
        let (app, stub, _) = try await makeApp { store, tenant in
            try await self.seedCollection(store: store, tenant: tenant, linkSecond: false)
        }
        let item = currentMovie()
        stub.itemResult = .success(item)
        let second = nextMovie()
        stub.itemsPageResult = .success(MediaItemsPage(
            items: [
                MediaItem(id: "remake", name: "未来篇", kind: .movie, tmdbID: "9999"),
                second,
            ],
            startIndex: 0, totalRecordCount: 2))

        let model = DetailViewModel(item: item)
        model.attach(app)
        await model.load()

        XCTAssertEqual(model.movieCollectionEntries.compactMap { $0.item?.id },
                       ["movie-past", "movie-future"])
        XCTAssertGreaterThan(stub.callCount("itemsPage"), 0, "缺对应时才会搜片库")
        XCTAssertEqual(stub.lastItemsPageQuery?.searchTerm, "未来篇")
        XCTAssertEqual(stub.lastItemsPageQuery?.kinds, [.movie])
        XCTAssertEqual(stub.lastItemsPageQuery?.recursive, true)
    }

    /// **片库没有、TMDB 有**：仍进入同系列轨道，用 TMDB 的标题 / 简介 / 图片展示为
    /// 「未入库」占位；不能用「本地找不到」把整部电影从系列里裁掉。
    func testCollectionMissingFromLibraryStillShowsTMDBPlaceholder() async throws {
        let (app, stub, _) = try await makeApp { store, tenant in
            try await self.seedCollection(
                store: store, tenant: tenant, linkSecond: false, saveSecondItem: false)
        }
        let item = currentMovie()
        stub.itemResult = .success(item)
        stub.itemsPageResult = .success(MediaItemsPage(
            items: [], startIndex: 0, totalRecordCount: 0))

        let model = DetailViewModel(item: item)
        model.attach(app)
        await model.load()

        XCTAssertTrue(model.hasMovieCollection,
                      "另一部不在片库也要让 TMDB 合集轨道出现")
        XCTAssertEqual(model.movieCollectionEntries.count, 2)
        XCTAssertEqual(model.movieCollectionEntries[0].item?.id, "movie-past")
        XCTAssertNil(model.movieCollectionEntries[1].item, "片库没有 → 未入库占位")
        XCTAssertEqual(model.movieCollectionEntries[1].id, "tmdb:1002")
        XCTAssertEqual(model.movieCollectionDisplayTitle(for: model.movieCollectionEntries[1]),
                       "未来篇")
        XCTAssertEqual(model.movieCollectionOverview(for: model.movieCollectionEntries[1]),
                       "未来的简介")
        let thumb = model.movieCollectionThumbTarget(
            for: model.movieCollectionEntries[1], width: 400)
        XCTAssertEqual(thumb.url?.absoluteString.contains("future-backdrop.jpg"), true)
    }

    // MARK: - 切换电影：替换栈顶详情路由

    func testReplaceDetailSwapsTopRouteWithoutGrowingStack() {
        for compact in [false, true] {
            let app = AppModel()
            app.phase = .ready
            app.reduceMotion = true
            app.setCompact(compact)

            let first = currentMovie()
            let second = nextMovie()
            app.openDetail(first)
            let initial = compact ? app.navPath(for: .home) : app.path
            XCTAssertEqual(initial.count, 1)

            XCTAssertTrue(app.replaceDetail(with: second))

            let routes = compact ? app.navPath(for: .home) : app.path
            XCTAssertEqual(routes.count, 1, "切换是替换当前详情，不能再压一层返回栈")
            guard case .detail(let shown, _)? = routes.last else {
                return XCTFail("栈顶应仍是详情路由")
            }
            XCTAssertEqual(shown.id, second.id)
            if compact {
                XCTAssertTrue(app.path.isEmpty, "compact 布局只写各 Tab 自己的栈")
            } else {
                XCTAssertTrue(app.navPath(for: .home).isEmpty)
            }
        }
    }

    /// 换电影要求栈顶确实是详情页；非详情栈不能把无关页面替换掉。
    func testReplaceDetailDoesNothingWhenTopIsNotDetail() {
        let app = AppModel()
        app.phase = .ready
        app.reduceMotion = true
        app.setCompact(true)
        app.setNavPath([.bangumiCalendar], for: .home)

        XCTAssertFalse(app.replaceDetail(with: nextMovie()))
        XCTAssertEqual(app.navPath(for: .home), [.bangumiCalendar])
    }
}
