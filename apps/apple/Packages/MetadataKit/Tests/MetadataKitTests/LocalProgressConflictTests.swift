import CoreModel
import Foundation
import JellyfinKit
import GRDB
import XCTest
@testable import MetadataKit

final class LocalProgressConflictTests: XCTestCase {
    private func item(
        _ position: Double, name: String = "movie", lastPlayedAt: Date? = nil
    ) -> MediaItem {
        MediaItem(id: "item", name: name, kind: .movie,
                  playState: .init(played: false, percentage: position / 100,
                                   positionSeconds: position, lastPlayedAt: lastPlayedAt))
    }
    private func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    func testPendingProgressSurvivesReopenAndMergesFreshMetadata() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let tenant = TenantID(profile: StubMediaServer().profile)
        var store = try MetadataCache.open(at: dir.url)
        try await store.recordPlaybackProgress(item: item(0), positionSeconds: 42, durationSeconds: 100,
                                               tenant: tenant, now: date(10))
        store = try MetadataCache.open(at: dir.url)
        let rows = try await store.saveItems([item(0, name: "fresh title")], tenant: tenant,
                                             now: date(20), requestStartedAt: date(15))
        let cached = try await store.item("item", tenant: tenant)
        XCTAssertEqual(rows.first?.playState?.positionSeconds, 42)
        XCTAssertEqual(cached?.item.playState?.positionSeconds, 42)
        XCTAssertEqual(cached?.item.name, "fresh title")
        let missing = try await store.saveItemsAndRail([], rail: "resume", tenant: tenant,
                                                       now: date(30), requestStartedAt: date(25))
        XCTAssertEqual(missing.first?.name, "fresh title", "补入继续观看不能覆盖刚刷新的元数据")
    }

    func testConfirmationKeepsOlderInflightRepliesProtectedButAllowsNewRemoteRewind() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let tenant = TenantID(profile: StubMediaServer().profile)
        let store = try MetadataCache.open(at: dir.url)
        try await store.recordPlaybackProgress(item: item(0), positionSeconds: 42, durationSeconds: 100,
                                               tenant: tenant, now: date(10))
        _ = try await store.saveItems([item(42)], tenant: tenant, now: date(20), requestStartedAt: date(15))
        let late = try await store.saveItems([item(0)], tenant: tenant, now: date(30), requestStartedAt: date(15))
        XCTAssertEqual(late.first?.playState?.positionSeconds, 42)
        let new = try await store.saveItems([item(12)], tenant: tenant, now: date(40), requestStartedAt: date(35))
        XCTAssertEqual(new.first?.playState?.positionSeconds, 12)
        let laterOld = try await store.saveItems([item(0)], tenant: tenant, now: date(50), requestStartedAt: date(15))
        XCTAssertEqual(laterOld.first?.playState?.positionSeconds, 12, "旧请求应保留最新已确认的服务端位置")
    }

    func testReplyStartedBeforeLocalWriteCannotConfirmCoincidentallyMatchingPosition() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let tenant = TenantID(profile: StubMediaServer().profile)
        let store = try MetadataCache.open(at: dir.url)
        try await store.recordPlaybackProgress(item: item(0), positionSeconds: 42, durationSeconds: 100,
                                               tenant: tenant, now: date(10))
        _ = try await store.saveItems([item(42)], tenant: tenant, now: date(20), requestStartedAt: date(5))
        let next = try await store.saveItems([item(0)], tenant: tenant, now: date(30), requestStartedAt: date(25))
        XCTAssertEqual(next.first?.playState?.positionSeconds, 42)
    }

    func testNewLocalRewindReplacesPriorPendingPositionAndOtherTenantIsUnaffected() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let tenant = TenantID(profile: StubMediaServer().profile)
        let store = try MetadataCache.open(at: dir.url)
        for (position, time) in [(42.0, 10.0), (12.0, 20.0)] {
            try await store.recordPlaybackProgress(item: item(0), positionSeconds: position, durationSeconds: 100,
                                                   tenant: tenant, now: date(time))
        }
        let old = try await store.saveItems([item(42)], tenant: tenant, now: date(30), requestStartedAt: date(25))
        XCTAssertEqual(old.first?.playState?.positionSeconds, 12)
        let other = TenantID(profile: StubMediaServer(profileID: "other:user").profile)
        let rows = try await store.saveItems([item(0)], tenant: other, now: date(30), requestStartedAt: date(25))
        XCTAssertEqual(rows.first?.playState?.positionSeconds, 0)
    }

    func testExplicitMarkUnplayedReleasesPendingProtection() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let tenant = TenantID(profile: StubMediaServer().profile)
        let store = try MetadataCache.open(at: dir.url)
        try await store.recordPlaybackProgress(item: item(0), positionSeconds: 42, durationSeconds: 100,
                                               tenant: tenant, now: date(10))
        try await store.updatePlayState(item(0).playState!, forItemID: "item", tenant: tenant, now: date(20))
        let fresh = try await store.saveItems([item(0)], tenant: tenant, now: date(30), requestStartedAt: date(25))
        XCTAssertEqual(fresh.first?.playState?.positionSeconds, 0)
    }

    func testEmptyResumeKeepsOnlyUnconfirmedLocalPlayback() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let tenant = TenantID(profile: StubMediaServer().profile)
        let store = try MetadataCache.open(at: dir.url)
        try await store.recordPlaybackProgress(item: item(0), positionSeconds: 42, durationSeconds: 100,
                                               tenant: tenant, now: date(10))
        let pending = try await store.saveItemsAndRail([], rail: "resume", tenant: tenant,
                                                       now: date(20), requestStartedAt: date(15))
        XCTAssertEqual(pending.first?.playState?.positionSeconds, 42)
        _ = try await store.saveItems([item(42)], tenant: tenant, now: date(30), requestStartedAt: date(25))
        let confirmed = try await store.saveItemsAndRail([], rail: "resume", tenant: tenant,
                                                         now: date(40), requestStartedAt: date(35))
        XCTAssertTrue(confirmed.isEmpty)
    }

    func testV3MigrationPreservesV2ItemsAndRails() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let tenant = TenantID(profile: StubMediaServer().profile)
        do {
            let pool = try DatabasePool(path: dir.url.appendingPathComponent("Media.sqlite").path)
            var migrator = DatabaseMigrator()
            migrator.registerMigration("createMediaSchemaV1") { try $0.execute(sql: Schema.createTables) }
            migrator.registerMigration("addTMDbSchemaV2") { try $0.execute(sql: Schema.createTMDbTables) }
            try migrator.migrate(pool)
            // 直接写旧 schema 的 item，不调用已依赖 v3 的新写接口。
            let oldPayload = PayloadCodec.encode(item(7))!
            try await pool.write { db in
                try db.execute(sql: "INSERT INTO item(tenant_id,item_id,kind,name,fetched_at,payload_version,payload) VALUES (?,?,?,?,?,?,?)",
                               arguments: [tenant.rawValue, "item", "Movie", "old", 1, Schema.payloadVersion, oldPayload])
            }
            try await MetadataStore(database: pool).saveRail([item(7)], rail: "resume", tenant: tenant)
        }
        let store = try MetadataCache.open(at: dir.url)
        let preserved = try await store.item("item", tenant: tenant)
        let rail = try await store.rail("resume", tenant: tenant)
        XCTAssertEqual(preserved?.item.playState?.positionSeconds, 7)
        XCTAssertEqual(rail?.items.first?.playState?.positionSeconds, 7)
        try await store.recordPlaybackProgress(item: item(7), positionSeconds: 42, durationSeconds: 100, tenant: tenant)
        let merged = try await store.saveItems([item(7)], tenant: tenant)
        XCTAssertEqual(merged.first?.playState?.positionSeconds, 42)
    }

    func testNaturalCompletionAcceptsServerPlayedFlagAndClearedResumePosition() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let server = StubMediaServer()
        var finished = item(0)
        finished.playState = .init(played: true, percentage: 1, positionSeconds: 0)
        server.latestResult = .success([finished])
        let store = try MetadataCache.open(at: dir.url)
        let repository = MediaRepository(server: server, store: store)
        await repository.recordFinalPlaybackProgress(item: item(0), positionSeconds: 99, durationSeconds: 100)
        let home = await repository.refreshHome()
        let disk = try await store.item("item", tenant: TenantID(profile: server.profile))
        XCTAssertTrue(home.snapshot.value.resume.isEmpty)
        XCTAssertEqual(disk?.item.playState, finished.playState)
        let refreshed = try await store.saveItems([finished], tenant: TenantID(profile: server.profile))
        XCTAssertEqual(refreshed.first?.playState, finished.playState)
    }

    func testCompletedPlaybackDoesNotReturnToResumeBeforeServerConfirmation() async throws {
        for disk in [false, true] {
            for response in [[], [item(0)], [item(100)]] {
                let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
                let server = StubMediaServer()
                server.resumeResult = .success([item(42)])
                server.latestResult = .success([item(0)])
                let store = disk ? try MetadataCache.open(at: dir.url) : nil
                let repository = MediaRepository(server: server, store: store)
                _ = await repository.refreshHome()
                await repository.recordFinalPlaybackProgress(item: item(42), positionSeconds: 100, durationSeconds: 100)
                let cached = await repository.cachedHome()
                XCTAssertTrue(cached?.value.resume.isEmpty == true, "完成后内存首页应立即移除续播卡片")

                server.resumeResult = .success(response)
                let home = await repository.refreshHome()
                XCTAssertTrue(home.snapshot.value.resume.isEmpty, "旧响应、空列表和 100% 位置都不能补回已播完条目；disk=\(disk)")
                XCTAssertEqual(home.snapshot.value.latest.first?.playState?.positionSeconds, 100,
                               "移除续播卡片应保留末次进度")
                if let store {
                    let reopened = MediaRepository(server: server, store: store)
                    let restored = await reopened.cachedHome()
                    XCTAssertTrue(restored?.value.resume.isEmpty == true)
                }
            }
        }
    }

    func testCompletedPlaybackStaysRemovedWhenResumeRefreshFailsAndCanBeReplayed() async throws {
        for disk in [false, true] {
            let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
            let server = StubMediaServer()
            server.resumeResult = .success([item(42)])
            server.latestResult = .success([item(0)])
            let store = disk ? try MetadataCache.open(at: dir.url) : nil
            let repository = MediaRepository(server: server, store: store)
            _ = await repository.refreshHome()
            await repository.recordFinalPlaybackProgress(item: item(42), positionSeconds: 99, durationSeconds: 100)
            server.resumeResult = .failure(JellyfinError(.transport("offline")))
            let failed = await repository.refreshHome()
            XCTAssertTrue(failed.snapshot.value.resume.isEmpty)
            if let store {
                let reopened = MediaRepository(server: server, store: store)
                let restored = await reopened.cachedHome()
                XCTAssertTrue(restored?.value.resume.isEmpty == true, "离线缓存不能恢复已完成的续播卡片")
            }

            await repository.recordFinalPlaybackProgress(item: item(0), positionSeconds: 12, durationSeconds: 100)
            server.resumeResult = .success([])
            let replayed = await repository.refreshHome()
            XCTAssertEqual(replayed.snapshot.value.resume.first?.playState?.positionSeconds, 12,
                           "重新播放到一半应正常出现在继续观看")
        }
    }

    func testConfirmedCompletionAllowsNewRemoteReplay() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let tenant = TenantID(profile: StubMediaServer().profile)
        let store = try MetadataCache.open(at: dir.url)
        try await store.recordPlaybackProgress(item: item(0), positionSeconds: 100, durationSeconds: 100,
                                              tenant: tenant, now: date(10))
        let confirmed = try await store.saveItemsAndRail([item(100)], rail: "resume", tenant: tenant,
                                                       now: date(20), requestStartedAt: date(15))
        XCTAssertTrue(confirmed.isEmpty)
        let replayed = try await store.saveItemsAndRail([item(12)], rail: "resume", tenant: tenant,
                                                      now: date(30), requestStartedAt: date(25))
        XCTAssertEqual(replayed.first?.playState?.positionSeconds, 12)
    }

    func testRepositoryProtectsAllNetworkProjectionsInDiskAndMemoryModes() async throws {
        for disk in [false, true] {
            let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
            let server = StubMediaServer()
            server.itemResult = .success(item(0, name: "fresh title"))
            server.resumeResult = .success([item(0)])
            server.latestResult = .success([item(0)])
            server.episodesResult = .success([item(0)])
            server.itemsPageRows = [item(0)]
            let store = disk ? try MetadataCache.open(at: dir.url) : nil
            let repository = MediaRepository(server: server, store: store)
            await repository.recordFinalPlaybackProgress(item: item(0), positionSeconds: 42, durationSeconds: 100)
            let home = await repository.refreshHome()
            let detail = try await repository.refreshDetail(itemID: "item")
            let page = try await repository.refreshPage(.init(parentID: "lib"), startIndex: 0, limit: 100)
            let episodes = try await repository.refreshEpisodes(seriesID: "series", seasonID: "season")
            XCTAssertEqual(home.snapshot.value.resume.first?.playState?.positionSeconds, 42)
            XCTAssertEqual(home.snapshot.value.latest.first?.playState?.positionSeconds, 42)
            XCTAssertEqual(detail.snapshot.value.item.playState?.positionSeconds, 42)
            XCTAssertEqual(detail.snapshot.value.item.name, "fresh title")
            XCTAssertEqual(page.value.items.first?.playState?.positionSeconds, 42)
            XCTAssertEqual(episodes.first?.playState?.positionSeconds, 42)
        }
    }

    func testNotFoundPurgesDeletedItemAndVerifySupplementedResumeCleansStaleEntries() async throws {
        for disk in [false, true] {
            let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
            let server = StubMediaServer()
            let store = disk ? try MetadataCache.open(at: dir.url) : nil
            let repository = MediaRepository(server: server, store: store)
            await repository.recordFinalPlaybackProgress(item: item(0, name: "Deleted"), positionSeconds: 42, durationSeconds: 100)
            server.resumeResult = .success([])
            let home = await repository.refreshHome()
            XCTAssertEqual(home.snapshot.value.resume.map(\.id), ["item"])

            server.itemResult = .failure(JellyfinError(.http(status: 404)))
            let purged = await repository.verifySupplementedResume()
            XCTAssertEqual(purged, ["item"], "404 校验应自动移除服务端已删除的续播条目；disk=\(disk)")
            let after = await repository.refreshHome()
            XCTAssertTrue(after.snapshot.value.resume.isEmpty, "清理后刷新首页不应再复活已删除条目；disk=\(disk)")
            let cached = await repository.cachedItem(itemID: "item")
            XCTAssertNil(cached, "404 清理应同步移除条目缓存；disk=\(disk)")
        }
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ initial: Date) { self.current = initial }
        func set(_ value: Date) { lock.lock(); current = value; lock.unlock() }
        func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
    }

    func testConfirmPlaybackProgressReleasesProtectionForShortWatches() async throws {
        for disk in [false, true] {
            let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
            let server = StubMediaServer()
            let clock = TestClock(Date(timeIntervalSince1970: 100))
            let store = disk ? try MetadataCache.open(at: dir.url) : nil
            let repository = MediaRepository(server: server, store: store, now: { clock.now() })
            await repository.recordFinalPlaybackProgress(
                item: item(0, name: "Short"), positionSeconds: 10, durationSeconds: 5_000, recordedAt: clock.now())
            clock.set(Date(timeIntervalSince1970: 105))
            await repository.confirmPlaybackProgress(itemID: "item", recordedAt: Date(timeIntervalSince1970: 100))
            clock.set(Date(timeIntervalSince1970: 110))
            server.resumeResult = .success([])
            let home = await repository.refreshHome()
            XCTAssertTrue(home.snapshot.value.resume.isEmpty, "服务端确认收到停止上报后，未入续播的短时观看不应滞留首页；disk=\(disk)")
        }
    }

    func testOtherClientPlayedAfterLocalWriteWinsAndReleasesProtection() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let tenant = TenantID(profile: StubMediaServer().profile)
        let store = try MetadataCache.open(at: dir.url)
        try await store.recordPlaybackProgress(
            item: item(0), positionSeconds: 42, durationSeconds: 100,
            tenant: tenant, now: date(10))

        // LastPlayedDate is newer than this client's local write: another client
        // must have played after us, so the server snapshot takes over.
        let remote = item(90, lastPlayedAt: date(100))
        let adopted = try await store.saveItems(
            [remote], tenant: tenant, now: date(200), requestStartedAt: date(150))
        XCTAssertEqual(adopted.first?.playState?.positionSeconds, 90)

        // Adoption confirms the new state; a later remote move is then accepted
        // even if it doesn't update the timestamp again.
        let next = try await store.saveItems(
            [item(120)], tenant: tenant, now: date(300), requestStartedAt: date(250))
        XCTAssertEqual(next.first?.playState?.positionSeconds, 120)
    }

    func testExpiredUnconfirmedProgressYieldsToRemoteWithoutLastPlayedDate() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let tenant = TenantID(profile: StubMediaServer().profile)
        let store = try MetadataCache.open(at: dir.url)
        try await store.recordPlaybackProgress(
            item: item(0), positionSeconds: 42, durationSeconds: 100,
            tenant: tenant, now: date(10))
        let expiration = 10 + LocalPlaybackProgress.unconfirmedProtectionInterval

        let almostExpired = try await store.saveItems(
            [item(90)], tenant: tenant,
            now: date(expiration - 1), requestStartedAt: date(expiration - 1))
        XCTAssertEqual(almostExpired.first?.playState?.positionSeconds, 42,
                       "保护期内仍以未确认的本地末次进度为准")

        let lateReply = try await store.saveItems(
            [item(90)], tenant: tenant,
            now: date(expiration + 60), requestStartedAt: date(expiration - 1))
        XCTAssertEqual(lateReply.first?.playState?.positionSeconds, 42,
                       "过期前发出的迟到回包仍按原保护边界处理")

        let emptyResume = try await store.saveItemsAndRail(
            [], rail: "resume", tenant: tenant,
            now: date(expiration), requestStartedAt: date(expiration))
        XCTAssertTrue(emptyResume.isEmpty, "已过期的未确认记录不应补回继续观看列表")

        let expired = try await store.saveItems(
            [item(90)], tenant: tenant,
            now: date(expiration), requestStartedAt: date(expiration))
        XCTAssertEqual(expired.first?.playState?.positionSeconds, 90,
                       "没有 LastPlayedDate 时，超时保护也不能永久压住远端进度")
    }

    func testRepositoryAdoptsLaterServerPlayAndExpiredPendingProgress() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let server = StubMediaServer()
        let store = try MetadataCache.open(at: dir.url)
        let clock = TestClock(Date(timeIntervalSince1970: 100))
        let repository = MediaRepository(
            server: server, store: store, now: { clock.now() })

        await repository.recordFinalPlaybackProgress(
            item: item(0), positionSeconds: 42, durationSeconds: 100)
        clock.set(Date(timeIntervalSince1970: 200))
        server.itemResult = .success(item(90, lastPlayedAt: Date(timeIntervalSince1970: 160)))
        let adopted = try await repository.refreshItem(itemID: "item")
        XCTAssertEqual(adopted.playState?.positionSeconds, 90,
                       "另一客户端在本地写回后播放过：LastPlayedDate 应解除本地锁")

        let expiredDir = try TemporaryDirectory(); defer { expiredDir.cleanUp() }
        let expiredServer = StubMediaServer()
        let expiredStore = try MetadataCache.open(at: expiredDir.url)
        let expiredClock = TestClock(Date(timeIntervalSince1970: 100))
        let expiredRepository = MediaRepository(
            server: expiredServer, store: expiredStore, now: { expiredClock.now() })
        await expiredRepository.recordFinalPlaybackProgress(
            item: item(0), positionSeconds: 42, durationSeconds: 100)
        expiredClock.set(
            Date(timeIntervalSince1970: 100 + LocalPlaybackProgress.unconfirmedProtectionInterval))
        expiredServer.itemResult = .success(item(90))
        let expired = try await expiredRepository.refreshItem(itemID: "item")
        XCTAssertEqual(expired.playState?.positionSeconds, 90,
                       "没有 LastPlayedDate 时，过期保护也应让远端接管")
    }

    func testMemoryFallbackAdoptsLaterServerPlayAndExpiredPendingProgress() async throws {
        let server = StubMediaServer()
        let clock = TestClock(Date(timeIntervalSince1970: 100))
        let repository = MediaRepository(
            server: server, store: nil, now: { clock.now() },
            rustCoreLibraryPath: nil, useSharedCore: false)
        await repository.recordFinalPlaybackProgress(
            item: item(0), positionSeconds: 42, durationSeconds: 100)
        clock.set(Date(timeIntervalSince1970: 200))
        server.itemResult = .success(item(90, lastPlayedAt: Date(timeIntervalSince1970: 160)))
        let adopted = try await repository.refreshItem(itemID: "item")
        XCTAssertEqual(adopted.playState?.positionSeconds, 90)

        let expiredServer = StubMediaServer()
        let expiredClock = TestClock(Date(timeIntervalSince1970: 100))
        let expiredRepository = MediaRepository(
            server: expiredServer, store: nil, now: { expiredClock.now() },
            rustCoreLibraryPath: nil, useSharedCore: false)
        await expiredRepository.recordFinalPlaybackProgress(
            item: item(0), positionSeconds: 42, durationSeconds: 100)
        expiredClock.set(
            Date(timeIntervalSince1970: 100 + LocalPlaybackProgress.unconfirmedProtectionInterval))
        expiredServer.itemResult = .success(item(90))
        let expired = try await expiredRepository.refreshItem(itemID: "item")
        XCTAssertEqual(expired.playState?.positionSeconds, 90)
    }

    func testLastPlayedDateToleranceAndInflightBoundary() async throws {
        let dir = try TemporaryDirectory(); defer { dir.cleanUp() }
        let tenant = TenantID(profile: StubMediaServer().profile)
        let store = try MetadataCache.open(at: dir.url)
        try await store.recordPlaybackProgress(
            item: item(0), positionSeconds: 42, durationSeconds: 100,
            tenant: tenant, now: date(1_000_000))

        let withinTolerance = try await store.saveItems(
            [item(90, lastPlayedAt: date(1_000_020))], tenant: tenant,
            now: date(1_000_100), requestStartedAt: date(1_000_050))
        XCTAssertEqual(withinTolerance.first?.playState?.positionSeconds, 42,
                       "30 秒容差内的 LastPlayedDate 不能误判为其它客户端的新播放")

        let beyondTolerance = try await store.saveItems(
            [item(90, lastPlayedAt: date(1_000_031))], tenant: tenant,
            now: date(1_000_100), requestStartedAt: date(1_000_050))
        XCTAssertEqual(beyondTolerance.first?.playState?.positionSeconds, 90,
                       "超过 30 秒容差才采用远端")

        let oldDir = try TemporaryDirectory(); defer { oldDir.cleanUp() }
        let oldStore = try MetadataCache.open(at: oldDir.url)
        try await oldStore.recordPlaybackProgress(
            item: item(0), positionSeconds: 42, durationSeconds: 100,
            tenant: tenant, now: date(1_000_000))
        let lateReply = try await oldStore.saveItems(
            [item(90, lastPlayedAt: date(2_000_000))], tenant: tenant,
            now: date(2_000_000), requestStartedAt: date(999_999))
        XCTAssertEqual(lateReply.first?.playState?.positionSeconds, 42,
                       "本地写回前发出的请求不能用更晚的 LastPlayedDate 推翻本地进度")
    }
}
