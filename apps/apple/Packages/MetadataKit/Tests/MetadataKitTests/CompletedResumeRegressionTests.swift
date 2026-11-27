import CoreModel
import Foundation
import JellyfinKit
import XCTest
@testable import MetadataKit

final class CompletedResumeRegressionTests: XCTestCase {
    private func item(_ position: Double) -> MediaItem {
        MediaItem(id: "episode", name: "Episode", kind: .episode,
                  playState: .init(played: false, percentage: position / 100, positionSeconds: position))
    }

    func testRepeatedRefreshDoesNotTreatTailPositionChangesAsReplay() async throws {
        for disk in [false, true] {
            let directory = try TemporaryDirectory(); defer { directory.cleanUp() }
            let server = StubMediaServer()
            let store = disk ? try MetadataCache.open(at: directory.url) : nil
            let repository = MediaRepository(server: server, store: store)
            await repository.recordFinalPlaybackProgress(item: item(0), positionSeconds: 99, durationSeconds: 100)
            for position in [99.0, 100, 98, 100] {
                server.resumeResult = .success([item(position)])
                let refreshed = await repository.refreshHome()
                XCTAssertTrue(refreshed.snapshot.value.resume.isEmpty,
                              "片尾位置校正不能撤销完成状态；disk=\(disk), position=\(position)")
            }
            server.resumeResult = .success([item(12)])
            let replayed = await repository.refreshHome()
            XCTAssertEqual(replayed.snapshot.value.resume.first?.playState?.positionSeconds, 12)
        }
    }

    func testMissingProgressPreservesCompletionAndAllowsLaterReplay() async throws {
        for disk in [false, true] {
            let directory = try TemporaryDirectory(); defer { directory.cleanUp() }
            let server = StubMediaServer()
            let store = disk ? try MetadataCache.open(at: directory.url) : nil
            let repository = MediaRepository(server: server, store: store)
            await repository.recordFinalPlaybackProgress(item: item(0), positionSeconds: 99, durationSeconds: 100)
            server.resumeResult = .success([item(99)])
            _ = await repository.refreshHome()
            var missing = item(0)
            missing.playState = nil
            server.resumeResult = .success([missing])
            let incomplete = await repository.refreshHome()
            XCTAssertTrue(incomplete.snapshot.value.resume.isEmpty, "缺少进度字段不能撤销完成状态；disk=\(disk)")

            server.resumeResult = .success([item(12)])
            let replayed = await repository.refreshHome()
            XCTAssertEqual(replayed.snapshot.value.resume.first?.playState?.positionSeconds, 12,
                           "缺少进度字段不能导致完成记录永久阻止重看；disk=\(disk)")
        }
    }

    func testFilteringResumeStillPersistsServerConfirmation() async throws {
        let directory = try TemporaryDirectory(); defer { directory.cleanUp() }
        let store = try MetadataCache.open(at: directory.url)
        let tenant = TenantID(profile: StubMediaServer().profile)
        let original = item(0)
        try await store.saveRail([original], rail: "latest", tenant: tenant)
        try await store.recordPlaybackProgress(item: original, positionSeconds: 99, durationSeconds: 100,
                                              tenant: tenant, now: Date(timeIntervalSince1970: 10))
        var confirmed = original
        confirmed.name = "Updated episode"
        confirmed.playState = .init(played: true, percentage: 1, positionSeconds: 0)
        let visible = try await store.saveItemsAndRail([confirmed], rail: "resume", tenant: tenant,
                                                     now: Date(timeIntervalSince1970: 20),
                                                     requestStartedAt: Date(timeIntervalSince1970: 15))
        XCTAssertTrue(visible.isEmpty)
        let canonical = try await store.item(original.id, tenant: tenant)
        let latest = try await store.rail("latest", tenant: tenant)
        XCTAssertEqual(canonical?.item.playState, confirmed.playState, "过滤续播列表不能丢弃已确认的条目更新")
        XCTAssertEqual(canonical?.item.name, confirmed.name)
        XCTAssertEqual(latest?.items.first?.playState, confirmed.playState)
    }

    func testFilteredServerConfirmationAlsoUpdatesCachedItemAndDetail() async throws {
        for disk in [false, true] {
            let directory = try TemporaryDirectory(); defer { directory.cleanUp() }
            let server = StubMediaServer()
            let store = disk ? try MetadataCache.open(at: directory.url) : nil
            let repository = MediaRepository(server: server, store: store)
            server.itemResult = .success(item(0))
            _ = try await repository.refreshDetail(itemID: "episode", kindHint: .episode)
            await repository.recordFinalPlaybackProgress(item: item(0), positionSeconds: 99, durationSeconds: 100)
            var confirmed = item(0)
            confirmed.playState = .init(played: true, percentage: 1, positionSeconds: 0)
            server.resumeResult = .success([confirmed])
            let home = await repository.refreshHome()
            XCTAssertTrue(home.snapshot.value.resume.isEmpty)
            let cachedItem = await repository.cachedItem(itemID: "episode")
            let cachedDetail = await repository.cachedDetail(itemID: "episode")
            XCTAssertEqual(cachedItem?.value.playState, confirmed.playState,
                           "续播卡片被过滤时，条目缓存也必须收到已看确认；disk=\(disk)")
            XCTAssertEqual(cachedDetail?.value.item.playState, confirmed.playState,
                           "详情缓存不能保留确认前的末次进度；disk=\(disk)")
        }
    }

    func testRewatchKeepsPlayedFlagAndResumesBeforeServerCatchesUp() async throws {
        for disk in [false, true] {
            let directory = try TemporaryDirectory(); defer { directory.cleanUp() }
            let server = StubMediaServer()
            let store = disk ? try MetadataCache.open(at: directory.url) : nil
            let repository = MediaRepository(server: server, store: store)
            await repository.recordFinalPlaybackProgress(item: item(0), positionSeconds: 99, durationSeconds: 100)
            var watched = item(0)
            watched.playState = .init(played: true, percentage: 1, positionSeconds: 0)
            server.latestResult = .success([watched])
            _ = await repository.refreshHome()

            server.latestResult = .success([])
            await repository.recordFinalPlaybackProgress(item: watched, positionSeconds: 12, durationSeconds: 100)
            let replayed = await repository.refreshHome()
            XCTAssertEqual(replayed.snapshot.value.resume.first?.playState?.positionSeconds, 12,
                           "已看条目重看到一半，不能因服务端暂未返回续播记录而丢失；disk=\(disk)")
            XCTAssertEqual(replayed.snapshot.value.resume.first?.playState?.played, true,
                           "提供续播不能擅自撤销服务端的已看标记")
            XCTAssertEqual(replayed.snapshot.value.resume.first?.playState?.percentage, 0.12,
                           "重看时应显示本轮播放比例，不能因历史已看而显示 100%")
        }
    }
}
