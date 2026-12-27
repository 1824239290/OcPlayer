import CoreModel
import Foundation
import JellyfinKit
import MetadataKit
@testable import OcPlayer
import XCTest

/// 详情页分集列表（STALE-03）与合集成员（STALE-04）的内存快照 TTL 回源回归测试，
/// 以及不可用文件条目（STALE-02）在详情页的主按钮禁用校验。
@MainActor
final class DetailSnapshotFreshnessTests: XCTestCase {

    /// 可手动推进的虚拟时钟：供 `MetadataCoordinator` / `MediaRepository` 与 `DetailViewModel` 共用。
    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ initial: Date) {
            current = initial
        }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func advance(by seconds: TimeInterval) {
            lock.lock()
            current = current.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DetailFreshness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "DetailFreshness-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
    }

    private func makeApp(clock: MutableClock) async throws -> (AppModel, StubMediaServer) {
        let coordinator = MetadataCoordinator(now: { clock.now() })
        let app = AppModel(
            metadata: coordinator,
            tmdb: TMDbCoordinator(defaults: try XCTUnwrap(defaults), sessionConfiguration: nil),
            preferences: try XCTUnwrap(defaults))
        app.metadata.setup(directory: directory)
        let ready = await app.metadata.waitUntilReady()
        XCTAssertTrue(ready, "临时目录建库应成功")
        let stub = StubMediaServer()
        app.phase = .ready
        app.server = stub
        app.sessionGeneration = 1
        return (app, stub)
    }

    // MARK: - STALE-03：分集内存快照 TTL

    func testEpisodesMemorySnapshotSkipsNetworkWithinTTL() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let (app, stub) = try await makeApp(clock: clock)

        let series = MediaItem(id: "series-1", name: "葬送的芙莉莲", kind: .series)
        let ep1 = MediaItem(id: "ep-1", name: "旅程的终点", kind: .episode, seriesID: series.id, seasonID: "season-1", seasonNumber: 1, episodeNumber: 1)
        stub.episodesResult = .success([ep1])

        // 首次进入并拉取分集，写入仓储内存快照。
        let first = DetailViewModel(item: series)
        first.attach(app)
        first.selectedSeasonID = "season-1"
        await first.loadEpisodes()
        XCTAssertEqual(stub.callCount("episodes"), 1)
        XCTAssertEqual(first.episodes.map(\.id), ["ep-1"])

        // 推进时间仍在 TTL（5 分钟）内：新进详情页应直接命中内存快照，不再发网络请求。
        clock.advance(by: DetailViewModel.detailFreshness - 30)
        let ep2 = MediaItem(id: "ep-2", name: "那不是魔法", kind: .episode, seriesID: series.id, seasonID: "season-1", seasonNumber: 1, episodeNumber: 2)
        stub.episodesResult = .success([ep1, ep2])

        let second = DetailViewModel(item: series)
        second.attach(app)
        second.selectedSeasonID = "season-1"
        await second.loadEpisodes()

        XCTAssertEqual(stub.callCount("episodes"), 1, "TTL 内的内存快照不应重复打网络")
        XCTAssertEqual(second.episodes.map(\.id), ["ep-1"])
    }

    func testEpisodesMemorySnapshotRevalidatesAfterTTLExpires() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let (app, stub) = try await makeApp(clock: clock)

        let series = MediaItem(id: "series-1", name: "葬送的芙莉莲", kind: .series)
        let ep1 = MediaItem(id: "ep-1", name: "旅程的终点", kind: .episode, seriesID: series.id, seasonID: "season-1", seasonNumber: 1, episodeNumber: 1)
        let ep2 = MediaItem(id: "ep-2", name: "那不是魔法", kind: .episode, seriesID: series.id, seasonID: "season-1", seasonNumber: 1, episodeNumber: 2)
        stub.episodesResult = .success([ep1, ep2])

        let first = DetailViewModel(item: series)
        first.attach(app)
        first.selectedSeasonID = "season-1"
        await first.loadEpisodes()
        XCTAssertEqual(stub.callCount("episodes"), 1)
        XCTAssertEqual(first.episodes.map(\.id), ["ep-1", "ep-2"])

        // 服务端删掉了第 2 集，同时 App 在会话内挂了超过 TTL。
        clock.advance(by: DetailViewModel.detailFreshness + 60)
        stub.episodesResult = .success([ep1])

        let second = DetailViewModel(item: series)
        second.attach(app)
        second.selectedSeasonID = "season-1"
        await second.loadEpisodes()

        XCTAssertEqual(stub.callCount("episodes"), 2, "内存快照超过 TTL 后必须回源确认分集列表")
        XCTAssertEqual(second.episodes.map(\.id), ["ep-1"], "回源结果应覆盖旧内存快照，已删分集消失")
    }

    // MARK: - STALE-04：合集成员内存快照 TTL

    func testCollectionMembersMemorySnapshotSkipsNetworkWithinTTL() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let (app, stub) = try await makeApp(clock: clock)

        let boxSet = MediaItem(id: "box-1", name: "指环王合集", kind: .boxSet)
        let m1 = MediaItem(id: "m-1", name: "护戒使者", kind: .movie)
        stub.itemsPageResult = .success(MediaItemsPage(items: [m1], startIndex: 0, totalRecordCount: 1))

        let first = DetailViewModel(item: boxSet)
        first.attach(app)
        await first.loadMembers(reset: true)
        XCTAssertEqual(stub.callCount("itemsPage"), 1)
        XCTAssertEqual(first.collectionMembers.map(\.id), ["m-1"])

        clock.advance(by: DetailViewModel.detailFreshness - 30)
        let m2 = MediaItem(id: "m-2", name: "双塔奇兵", kind: .movie)
        stub.itemsPageResult = .success(MediaItemsPage(items: [m1, m2], startIndex: 0, totalRecordCount: 2))

        let second = DetailViewModel(item: boxSet)
        second.attach(app)
        await second.loadMembers(reset: true)

        XCTAssertEqual(stub.callCount("itemsPage"), 1, "TTL 内的合集成员内存快照不应重复请求")
        XCTAssertEqual(second.collectionMembers.map(\.id), ["m-1"])
    }

    func testCollectionMembersMemorySnapshotRevalidatesAfterTTLExpires() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let (app, stub) = try await makeApp(clock: clock)

        let boxSet = MediaItem(id: "box-1", name: "指环王合集", kind: .boxSet)
        let m1 = MediaItem(id: "m-1", name: "护戒使者", kind: .movie)
        let m2 = MediaItem(id: "m-2", name: "双塔奇兵", kind: .movie)
        stub.itemsPageResult = .success(MediaItemsPage(items: [m1, m2], startIndex: 0, totalRecordCount: 2))

        let first = DetailViewModel(item: boxSet)
        first.attach(app)
        await first.loadMembers(reset: true)
        XCTAssertEqual(stub.callCount("itemsPage"), 1)
        XCTAssertEqual(first.collectionMembers.map(\.id), ["m-1", "m-2"])

        // 服务端移除一部影片，推进时钟超过 TTL 后重新加载首屏（startIndex == 0）。
        clock.advance(by: DetailViewModel.detailFreshness + 60)
        stub.itemsPageResult = .success(MediaItemsPage(items: [m1], startIndex: 0, totalRecordCount: 1))

        let second = DetailViewModel(item: boxSet)
        second.attach(app)
        await second.loadMembers(reset: true)

        XCTAssertEqual(stub.callCount("itemsPage"), 2, "合集成员内存快照超过 TTL 后必须回源")
        XCTAssertEqual(stub.lastItemsPageQuery?.startIndex, 0, "reset 时必须从 startIndex = 0 回源")
        XCTAssertEqual(second.collectionMembers.map(\.id), ["m-1"], "回源结果应覆盖旧成员快照")
    }

    // MARK: - STALE-02：不可播放文件条目的详情按钮态

    func testUnplayableFileLibraryMovieDisablesPrimaryAction() {
        let missingMovie = MediaItem(id: "file-movie-1", name: "已删电影", kind: .movie, playable: false)
        let model = DetailViewModel(item: missingMovie)

        XCTAssertNil(model.playableItem, "文件不可用时 playableItem 必须为 nil")
        XCTAssertEqual(
            model.primaryAction(moviePilotEnabled: false, moviePilotAuthenticated: false),
            .unavailable(label: "文件不可用")
        )
    }
}
