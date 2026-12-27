import CoreModel
import Foundation
import JellyfinKit
import MetadataKit
@testable import OcPlayer
import XCTest

/// 首页三条 Rail TTL 静默刷新（STALE-05）与 Bangumi 分区 TTL 自动同步判据（STALE-06）回归测试。
@MainActor
final class HomeAndBangumiRefreshFreshnessTests: XCTestCase {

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

    private struct SimulatedFailure: LocalizedError {
        var errorDescription: String? { "模拟网络不可达" }
    }

    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HomeBangumiFreshness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "HomeBangumiFreshness-\(UUID().uuidString)"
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

    // MARK: - STALE-05：首页进页 TTL 静默刷新

    func testHomeRefreshIfStaleSkipsWithinTTL() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let (app, stub) = try await makeApp(clock: clock)
        stub.latestResult = .success([MediaItem(id: "m-1", name: "老片", kind: .movie)])

        await app.loadHome(server: stub, generation: app.sessionGeneration)
        XCTAssertEqual(stub.callCount("latestItems"), 1)
        XCTAssertEqual(app.home.latest.map(\.id), ["m-1"])

        // 仍在 TTL 内：进首页不应再次发请求。
        clock.advance(by: AppModel.homeRefreshFreshness - 15)
        stub.latestResult = .success([MediaItem(id: "m-2", name: "新片", kind: .movie)])
        let didRefresh = await app.refreshHomeIfStale()

        XCTAssertFalse(didRefresh)
        XCTAssertEqual(stub.callCount("latestItems"), 1, "TTL 内切回首页不应重复打网络")
        XCTAssertEqual(app.home.latest.map(\.id), ["m-1"])
    }

    func testHomeRefreshIfStaleRefreshesOnceAfterTTLExpires() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let (app, stub) = try await makeApp(clock: clock)
        stub.latestResult = .success([
            MediaItem(id: "m-1", name: "已删番剧", kind: .series),
            MediaItem(id: "m-2", name: "保留番剧", kind: .series),
        ])

        await app.loadHome(server: stub, generation: app.sessionGeneration)
        XCTAssertEqual(stub.callCount("latestItems"), 1)

        // 超过 TTL：切回首页应静默回源一次并覆盖为最新结果。
        clock.advance(by: AppModel.homeRefreshFreshness + 10)
        stub.latestResult = .success([MediaItem(id: "m-2", name: "保留番剧", kind: .series)])
        let didRefresh = await app.refreshHomeIfStale()

        XCTAssertTrue(didRefresh)
        XCTAssertEqual(stub.callCount("latestItems"), 2, "超过 TTL 后切回首页必须静默刷新")
        XCTAssertEqual(app.home.latest.map(\.id), ["m-2"], "已删除条目应随回源消失")

        // 紧接着再进首页：刚刚刷新过，不应再请求。
        let second = await app.refreshHomeIfStale()
        XCTAssertFalse(second)
        XCTAssertEqual(stub.callCount("latestItems"), 2)
    }

    func testHomeRefreshIfStaleFailurePreservesExistingRails() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let (app, stub) = try await makeApp(clock: clock)
        stub.resumeResult = .success([MediaItem(id: "r-1", name: "继续观看", kind: .movie)])
        stub.latestResult = .success([MediaItem(id: "l-1", name: "最近添加", kind: .series)])

        await app.loadHome(server: stub, generation: app.sessionGeneration)
        XCTAssertEqual(app.home.resume.map(\.id), ["r-1"])
        XCTAssertEqual(app.home.latest.map(\.id), ["l-1"])

        // 超过 TTL 后网络全部失败：不能清空已有内容，且继续显示内容态 + 缓存提示。
        clock.advance(by: AppModel.homeRefreshFreshness + 30)
        stub.userViewsResult = .failure(SimulatedFailure())
        stub.resumeResult = .failure(SimulatedFailure())
        stub.nextUpResult = .failure(SimulatedFailure())
        stub.latestResult = .failure(SimulatedFailure())

        let didRefresh = await app.refreshHomeIfStale()
        XCTAssertTrue(didRefresh)
        XCTAssertEqual(app.home.resume.map(\.id), ["r-1"], "静默刷新失败不得清空既有继续观看")
        XCTAssertEqual(app.home.latest.map(\.id), ["l-1"], "静默刷新失败不得清空既有最近添加")
        XCTAssertEqual(app.homePresentation, .content, "有缓存内容时保持内容态，不退回错误页")
        XCTAssertNotNil(app.homeStaleNotice, "刷新失败时应保留缓存旧数据提示")
    }

    func testHomeRefreshIfStaleSkipsWhileAlreadyLoading() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let (app, stub) = try await makeApp(clock: clock)
        await app.loadHome(server: stub, generation: app.sessionGeneration)
        clock.advance(by: AppModel.homeRefreshFreshness + 60)

        app.home.isLoading = true
        let didRefresh = await app.refreshHomeIfStale()
        app.home.isLoading = false

        XCTAssertFalse(didRefresh, "已有加载在途时不应叠发静默刷新")
        XCTAssertEqual(stub.callCount("latestItems"), 1)
    }

    // MARK: - STALE-06：Bangumi 分区 TTL 自动同步判据

    func testBangumiAutoSyncPredicateHandlesNeverSyncedFreshAndStale() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let nowSeconds = Int(now.timeIntervalSince1970)

        XCTAssertTrue(
            BangumiHomeView.shouldAutoSyncCollections(updatedAt: 0, now: now),
            "从未同步过（updatedAt == 0）必须触发自动同步"
        )
        XCTAssertFalse(
            BangumiHomeView.shouldAutoSyncCollections(updatedAt: nowSeconds - 60, now: now),
            "1 分钟前刚同步过，TTL（30 分钟）内不应重复同步"
        )
        XCTAssertTrue(
            BangumiHomeView.shouldAutoSyncCollections(updatedAt: nowSeconds - 3_600, now: now),
            "1 小时前同步过，超过 TTL 必须重新触发增量同步"
        )
        XCTAssertTrue(
            BangumiHomeView.shouldAutoSyncCollections(
                updatedAt: nowSeconds - Int(BangumiHomeView.autoSyncFreshness), now: now),
            "刚好到达 TTL 边界应触发同步"
        )
        XCTAssertFalse(
            BangumiHomeView.shouldAutoSyncCollections(updatedAt: nowSeconds + 120, now: now),
            "设备时钟回拨导致 updatedAt 落在未来时不应反复触发同步"
        )
    }
}
