import CoreModel
import Foundation
import JellyfinKit
import MetadataKit
@testable import OcPlayer
import OcPlayerCore
import XCTest

/// 电影详情页的「章节」与所有详情页的「剧照」两个区块的加载层测试。
/// 真 AppModel + 真 SQLite + 替身服务器，全部离线。
@MainActor
final class MovieDetailChaptersAndStillsTests: XCTestCase {

    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MovieDetailChapters-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "MovieDetailChapters-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
    }

    private func makeApp(
        configureKey: Bool = false,
        seed: (MetadataStore, TenantID) async throws -> Void = { _, _ in }
    ) async throws -> (AppModel, StubMediaServer, MetadataStore) {
        if configureKey {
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

    private func movie(id: String = "movie-1") -> MediaItem {
        MediaItem(id: id, name: "电影", kind: .movie, year: 2015, tmdbID: "603")
    }

    // MARK: - 章节

    func testMovieLoadsChaptersFromServerWithTimesAndImages() async throws {
        let (app, stub, _) = try await makeApp()
        stub.chaptersResult = .success([
            JellyfinChapter(name: "开场", startSeconds: 0, imageTag: "ch0"),
            JellyfinChapter(name: "正片", startSeconds: 600, imageTag: "ch1"),
            JellyfinChapter(name: "片尾", startSeconds: 5400),
        ])
        stub.itemResult = .success(movie())

        let model = DetailViewModel(item: movie())
        model.attach(app)
        await model.load()

        XCTAssertEqual(model.chapters.map(\.name), ["开场", "正片", "片尾"])
        XCTAssertEqual(model.chapters.map(\.id), [0, 1, 2], "id 必须是原始下标（缩略图路由用它）")
        XCTAssertEqual(model.chapters[0].endSeconds, 600)
        XCTAssertEqual(model.chapters[1].endSeconds, 5400)
        XCTAssertNil(model.chapters[2].endSeconds)
        XCTAssertEqual(model.chapters[0].timeLabel, "0:00")
        XCTAssertEqual(model.chapters[1].timeLabel, "10:00")
        XCTAssertEqual(model.chapters[2].timeLabel, "1:30:00")
        XCTAssertEqual(stub.callCount("chapters"), 1, "只拉当前电影的章节")

        let image = model.chapterThumbTarget(for: model.chapters[0], width: 400)
        XCTAssertTrue(image.url?.absoluteString.contains("/Items/movie-1/Images/Chapter/0") == true)
        XCTAssertTrue(image.url?.absoluteString.contains("tag=ch0") == true)
        XCTAssertEqual(image.authHeader, stub.authorizationHeader)

        let fallback = model.chapterThumbTarget(for: model.chapters[2], width: 400)
        XCTAssertFalse(fallback.url?.absoluteString.contains("/Images/Chapter/") == true,
                       "没有章节图 tag 时不拼一个必然 404 的章节图地址")
    }

    /// 「文件里没有章节」= 服务端返回空列表。`chapters` 为空，视图按此整栏隐藏。
    func testMovieWithoutChaptersHasEmptyChapterList() async throws {
        let (app, stub, _) = try await makeApp()
        stub.itemResult = .success(movie())

        let model = DetailViewModel(item: movie())
        model.attach(app)
        await model.load()

        XCTAssertTrue(model.chapters.isEmpty)
        XCTAssertEqual(stub.callCount("chapters"), 1)
    }

    /// 章节接口失败不挂详情页：按「没有章节」静默处理，不把错误写进 loadError。
    func testChapterFailureIsSilentAndLeavesSectionHidden() async throws {
        let (app, stub, _) = try await makeApp()
        stub.chaptersResult = .failure(JellyfinError(.other("chapters unavailable")))
        stub.itemResult = .success(movie())

        let model = DetailViewModel(item: movie())
        model.attach(app)
        await model.load()

        XCTAssertTrue(model.chapters.isEmpty)
        XCTAssertNil(model.loadError, "章节失败不该让整个详情页变成错误态")
    }

    /// macOS 26 的详情 `.task` 可能在别的 await 途中被取消且不再重启；章节请求
    /// 不能跟着一起消失，否则章节栏要等整页重建才出现。
    func testChapterRequestSurvivesPageTaskCancellation() async throws {
        let (app, stub, _) = try await makeApp()
        stub.itemResult = .success(movie())
        stub.chaptersHandler = { _ in
            try await Task.sleep(for: .milliseconds(250))
            return [JellyfinChapter(name: "开场", startSeconds: 0, imageTag: "ch0")]
        }
        let model = DetailViewModel(item: movie())
        model.attach(app)
        let pageTask = Task { await model.load() }
        for _ in 0..<100 {
            if stub.callCount("chapters") > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(stub.callCount("chapters"), 1)

        pageTask.cancel()
        await pageTask.value
        for _ in 0..<100 {
            if !model.chapters.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(model.chapters.map(\.name), ["开场"],
                       "章节请求不能被详情页 task 的取消带走")
    }

    /// 章节只属于电影详情页：剧集详情页不请求、也不显示章节栏。
    func testSeriesDetailDoesNotRequestChapters() async throws {
        let (app, stub, _) = try await makeApp()
        stub.chaptersResult = .success([JellyfinChapter(name: "不该出现", startSeconds: 0)])
        let series = MediaItem(id: "series-1", name: "剧集", kind: .series)
        stub.itemResult = .success(series)

        let model = DetailViewModel(item: series)
        model.attach(app)
        await model.load()

        XCTAssertTrue(model.chapters.isEmpty)
        XCTAssertEqual(stub.callCount("chapters"), 0)
    }

    func testChapterTimestampFormatting() {
        let chapters = DetailViewModel.detailChapters(from: [
            JellyfinChapter(name: "a", startSeconds: 0),
            JellyfinChapter(name: "b", startSeconds: 65.9),
            JellyfinChapter(name: "c", startSeconds: 3600),
        ])
        XCTAssertEqual(chapters.map(\.timeLabel), ["0:00", "1:05", "1:00:00"])
        XCTAssertEqual(chapters[0].endSeconds, 65.9)
        XCTAssertEqual(chapters[1].endSeconds, 3600)
        XCTAssertNil(chapters[2].endSeconds)
    }

    // MARK: - 剧照

    func testMovieLoadsStillPathsFromTMDBOverlay() async throws {
        let item = movie()
        let (app, stub, _) = try await makeApp(configureKey: true) { store, tenant in
            try await store.saveTMDbLink(
                itemID: item.id, entityKey: .movie(603),
                source: .providerID, confidence: 1, tenant: tenant)
            try await store.saveTMDbPayload(
                .entity(TMDbEntity(
                    id: 603, mediaType: .movie, title: "电影",
                    backdropPath: "/main.jpg",
                    backdropPaths: ["/still-1.jpg", "/still-2.jpg"])),
                key: .movie(603), language: "zh-CN", lifetime: 3600)
        }
        stub.itemResult = .success(item)

        let model = DetailViewModel(item: item)
        model.attach(app)
        await model.load()

        XCTAssertEqual(model.stillPaths, ["/still-1.jpg", "/still-2.jpg"])
        XCTAssertTrue(model.hasStills)
        XCTAssertEqual(model.stills.map(\.id), ["/still-1.jpg", "/still-2.jpg"])

        let target = model.stillTarget(path: "/still-1.jpg", width: 600)
        XCTAssertEqual(target.url, TMDbImageSize.url(path: "/still-1.jpg", requestedWidth: 600))
        XCTAssertNil(target.authHeader, "TMDB CDN 图不带服务端凭证")
    }

    /// 升级前的缓存只有 `backdrop_path`：仍给一张剧照，不能整栏消失。
    func testStillPathsFallBackToLegacyBackdropAndDedupe() {
        let legacy = TMDbOverlay(
            source: .manual, confidence: 1, entityKey: .movie(1),
            backdropPath: "/legacy.jpg")
        XCTAssertEqual(DetailViewModel.stillPaths(from: legacy), ["/legacy.jpg"])

        let both = TMDbOverlay(
            source: .manual, confidence: 1, entityKey: .movie(1),
            backdropPath: "/legacy.jpg",
            backdropPaths: ["/a.jpg", "/a.jpg", "/b.jpg"])
        XCTAssertEqual(DetailViewModel.stillPaths(from: both), ["/a.jpg", "/b.jpg"],
                       "有 backdrops 列表时只用列表；重复路径只留一次")

        let noImages = TMDbOverlay(
            source: .manual, confidence: 1, entityKey: .movie(1), backdropPaths: [])
        XCTAssertEqual(DetailViewModel.stillPaths(from: noImages), [],
                       "TMDB 没有横图时整栏隐藏")
        XCTAssertEqual(DetailViewModel.stillPaths(from: nil), [])
    }

    func testSeriesDetailAlsoExposesStillPathsFromItsOverlay() async throws {
        let series = MediaItem(id: "series-1", name: "剧集", kind: .series)
        let (app, stub, _) = try await makeApp(configureKey: true) { store, tenant in
            try await store.saveTMDbLink(
                itemID: series.id, entityKey: .tv(1399),
                source: .providerID, confidence: 1, tenant: tenant)
            try await store.saveTMDbPayload(
                .entity(TMDbEntity(
                    id: 1399, mediaType: .tv, title: "剧集",
                    backdropPaths: ["/tv-still-1.jpg", "/tv-still-2.jpg"])),
                key: .tv(1399), language: "zh-CN", lifetime: 3600)
        }
        stub.itemResult = .success(series)

        let model = DetailViewModel(item: series)
        model.attach(app)
        await model.load()

        XCTAssertEqual(model.stillPaths, ["/tv-still-1.jpg", "/tv-still-2.jpg"],
                       "剧集详情页同样有剧照栏（「所有详情页」）")
    }

    func testCollectionDetailExposesStillPathsFromTMDBCollectionOverlay() async throws {
        let box = MediaItem(id: "box-1", name: "合集", kind: .boxSet)
        let (app, stub, _) = try await makeApp(configureKey: true) { store, tenant in
            try await store.saveTMDbLink(
                itemID: box.id, entityKey: .collection(210303),
                source: .providerID, confidence: 1, tenant: tenant)
            try await store.saveTMDbPayload(
                .entity(TMDbEntity(
                    id: 210303, mediaType: .collection, title: "合集",
                    backdropPaths: ["/collection-still.jpg"])),
                key: .collection(210303), language: "zh-CN", lifetime: 3600)
        }
        stub.itemResult = .success(box)

        let model = DetailViewModel(item: box)
        model.attach(app)
        await model.load()

        XCTAssertEqual(model.stillPaths, ["/collection-still.jpg"],
                       "合集详情页同样有剧照栏（「所有详情页」）")
    }

    /// 文件媒体库的剧照来自落库的刮削实体 JSON（Rust 侧字段名 `backdrops`）。
    func testFileLibraryProjectionReadsScrapedBackdrops() throws {
        let raw = Data(#"""
        {
          "sourceId": "src", "libraryId": "lib", "itemId": "movie-1",
          "kind": "movie", "title": "电影", "firstSeenAt": 0,
          "metadata": {
            "id": 603, "title": "电影", "backdrop_path": "/main.jpg",
            "backdrops": ["/still-a.jpg", "/still-b.jpg"]
          },
          "matchStatus": "matched", "playable": true
        }
        """#.utf8)
        let item = try JSONDecoder().decode(OcpFileLibrary.Item.self, from: raw)
        let overlay = try XCTUnwrap(FileLibraryProjection.tmdbOverlay(for: item))
        XCTAssertEqual(overlay.backdropPaths, ["/still-a.jpg", "/still-b.jpg"])
        XCTAssertEqual(DetailViewModel.stillPaths(from: overlay),
                       ["/still-a.jpg", "/still-b.jpg"])
    }
}
