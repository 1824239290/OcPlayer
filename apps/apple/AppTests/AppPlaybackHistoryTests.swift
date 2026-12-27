import CoreModel
import JellyfinKit
import OcPlayerCore
@testable import PlaybackKit
import XCTest
@testable import OcPlayer

@MainActor
final class AppPlaybackHistoryTests: XCTestCase {
    private var directory: URL!
    private var store: AppPlaybackHistoryStore!
    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        store = AppPlaybackHistoryStore(directory: directory)
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }
    private var item: MediaItem {
        MediaItem(id: "episode", name: "第一集", kind: .episode, runtimeSeconds: 1440,
                  playState: .init(played: false, percentage: 0, positionSeconds: 0))
    }
    private func record(_ id: String, source: String = "account-a", seconds: Double) -> AppPlaybackRecord {
        let day = Calendar.current.startOfDay(for: Date())
        return .init(id: id, sourceID: source, item: item, day: day, watchedAt: day.addingTimeInterval(3600), seconds: seconds)
    }

    func testCheckpointsAreCumulativeAndSurviveRelaunch() async throws {
        try await store.save(record("session-day", seconds: 30))
        try await store.save(record("session-day", seconds: 60))
        try await store.save(record("session-day", seconds: 60))
        try await store.save(record("session-day", seconds: 15))
        let reloaded = AppPlaybackHistoryStore(directory: directory!)
        let values = try await reloaded.read(sourceID: "account-a")
        XCTAssertEqual(values.count, 1)
        XCTAssertEqual(values.first?.seconds, 60)
        XCTAssertEqual(values.first?.item.playState?.played, false)
        XCTAssertEqual(values.first?.item.playState?.positionSeconds, 0)
    }

    func testDifferentSessionsAndAccountsRemainIndependent() async throws {
        try await store.save(record("s1", seconds: 20))
        try await store.save(record("s2", seconds: 40))
        try await store.save(record("s1", source: "account-b", seconds: 80))
        let a = try await store.read(sourceID: "account-a")
        let b = try await store.read(sourceID: "account-b")
        XCTAssertEqual(a.reduce(0) { $0 + $1.seconds }, 60)
        XCTAssertEqual(b.reduce(0) { $0 + $1.seconds }, 80)
    }

    func testRecorderFlushesPartialSessionOnPauseAndExit() async throws {
        let recorder = AppPlaybackRecorder(store: store)
        let now = Date()
        recorder.start(sourceID: "account-a", item: item)
        for second in 0...120 {
            recorder.sample(position: 300 + Double(second), playing: true, buffering: false, rate: 1,
                            time: Double(second), date: now.addingTimeInterval(Double(second)))
        }
        recorder.sample(position: 420, playing: false, buffering: false, rate: 1, time: 121, date: now.addingTimeInterval(121))
        await recorder.pendingWrite?.value
        var values = try await store.read(sourceID: "account-a")
        XCTAssertEqual(values.reduce(0) { $0 + $1.seconds }, 120, accuracy: 0.001)
        recorder.sample(position: 420, playing: false, buffering: false, rate: 1, time: 180, date: now.addingTimeInterval(180))
        await recorder.finish()?.value
        values = try await store.read(sourceID: "account-a")
        XCTAssertEqual(values.reduce(0) { $0 + $1.seconds }, 120, accuracy: 0.001)
        XCTAssertEqual(values.first?.item.playState?.played, false)
    }

    func testRecorderSplitsLocalMidnight() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let midnight = calendar.date(from: DateComponents(year: 2026, month: 11, day: 8))!
        let fixedStore = AppPlaybackHistoryStore(directory: directory, now: { midnight.addingTimeInterval(3600) })
        let recorder = AppPlaybackRecorder(store: fixedStore, calendar: calendar)
        recorder.start(sourceID: "account-a", item: item)
        recorder.sample(position: 0, playing: true, buffering: false, rate: 1, time: 0, date: midnight.addingTimeInterval(-0.5))
        recorder.sample(position: 1, playing: true, buffering: false, rate: 1, time: 1, date: midnight.addingTimeInterval(0.5))
        await recorder.finish()?.value
        let values = try await fixedStore.read(sourceID: "account-a", calendar: calendar)
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(Set(values.map(\.day)).count, 2)
        XCTAssertTrue(values.allSatisfy { abs($0.seconds - 0.5) < 0.001 })
        XCTAssertTrue(values.allSatisfy { calendar.isDate($0.day, inSameDayAs: $0.watchedAt) })
    }

    func testSwitchingItemsRetainsBothSessions() async throws {
        let recorder = AppPlaybackRecorder(store: store)
        recorder.start(sourceID: "account-a", item: item)
        recorder.sample(position: 0, playing: true, buffering: false, rate: 1, time: 0)
        recorder.sample(position: 1, playing: true, buffering: false, rate: 1, time: 1)
        recorder.start(sourceID: "account-b", item: MediaItem(id: "b", name: "第二集", kind: .episode))
        recorder.sample(position: 0, playing: true, buffering: false, rate: 1, time: 2)
        recorder.sample(position: 1, playing: true, buffering: false, rate: 1, time: 3)
        await recorder.finish()?.value
        let a = try await store.read(sourceID: "account-a")
        let b = try await store.read(sourceID: "account-b")
        XCTAssertEqual(a.first?.seconds, 1)
        XCTAssertEqual(b.first?.seconds, 1)
    }

    func testDirectLinkDoesNotPersistCredentials() {
        let request = PlaybackRequest(title: "测试影片", uri: "https://user:password@example.com/video.mkv?api_key=secret", authHeader: "secret")
        let value = AppPlaybackRecorder.localItem(for: request)
        XCTAssertFalse(value.id.contains("secret"))
        XCTAssertFalse(value.id.contains("password"))
        XCTAssertTrue(value.id.hasPrefix("local:"))
        XCTAssertEqual(value.kind, .other)
    }

    func testControllerRebindsClockAfterReplacingPlayerStateAndFlushesOnStop() async throws {
        let recorder = AppPlaybackRecorder(store: store)
        let controller = PlaybackController(watchRecorder: recorder)
        let previousRate = controller.rate
        defer { controller.rate = previousRate }
        controller.rate = 1
        let request = PlaybackRequest(title: "测试影片", uri: "/test.mp4")
        controller.prepareForPresentation(request)
        controller.startLocalViewingRecord(sourceID: "account-a", item: item)
        let previous = controller.state
        controller.state = PlayerState() // Real openPreparedRequest replaces this object.
        XCTAssertNil(previous.onPlaybackActivityChanged)
        XCTAssertNotNil(controller.state.onPlaybackActivityChanged)
        controller.activeRequest = request
        controller.state.apply(.stateChanged(.playing))
        try await Task.sleep(for: .milliseconds(350))
        controller.state.apply(.positionChanged(.milliseconds(350)))
        controller.state.apply(.stateChanged(.paused))
        await recorder.pendingWrite?.value
        controller.stopPlayback()
        await recorder.pendingWrite?.value
        let values = try await store.read(sourceID: "account-a")
        XCTAssertEqual(values.count, 1)
        XCTAssertGreaterThan(values[0].seconds, 0.25)
        XCTAssertLessThanOrEqual(values[0].seconds, 0.36)
        XCTAssertEqual(values[0].item.playState?.played, false)
    }

    func testRetentionWindowExpiresRecordsOlderThan180Days() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let t0 = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 12))!
        let oldRecord = AppPlaybackRecord(
            id: "old", sourceID: "account-a", item: item,
            day: calendar.startOfDay(for: t0), watchedAt: t0, seconds: 120)
        try await store.save(oldRecord, now: t0, calendar: calendar)

        // 179 天后仍在 180 天窗口内，应保留。
        let withinWindow = calendar.date(byAdding: .day, value: AppPlaybackHistoryStore.retentionDays - 1, to: t0)!
        let kept = try await store.read(sourceID: "account-a", now: withinWindow, calendar: calendar)
        XCTAssertEqual(kept.map(\.id), ["old"])

        // 181 天后超期：读取时自动淘汰并写回磁盘，同时保留新记录。
        let expiredNow = calendar.date(byAdding: .day, value: AppPlaybackHistoryStore.retentionDays + 1, to: t0)!
        let freshRecord = AppPlaybackRecord(
            id: "fresh", sourceID: "account-a", item: item,
            day: calendar.startOfDay(for: expiredNow), watchedAt: expiredNow, seconds: 90)
        try await store.save(freshRecord, now: expiredNow, calendar: calendar)

        let afterExpiry = try await store.read(sourceID: "account-a", now: expiredNow, calendar: calendar)
        XCTAssertEqual(afterExpiry.map(\.id), ["fresh"], "超过 180 天的本地观看记录必须自动过期淘汰")
    }

    func testMarkDeletedFlagsMatchingItemAndSeriesEpisodesAndDecodesLegacyJSON() async throws {
        let now = Date()
        let day = Calendar.current.startOfDay(for: now)
        let ep = MediaItem(id: "ep-1", name: "第 1 集", kind: .episode, seriesID: "series-99", seriesName: "已删番剧")
        let movie = MediaItem(id: "movie-1", name: "保留电影", kind: .movie)

        try await store.save(AppPlaybackRecord(id: "r1", sourceID: "srv-a", item: ep, day: day, watchedAt: now, seconds: 600), now: now)
        try await store.save(AppPlaybackRecord(id: "r2", sourceID: "srv-a", item: movie, day: day, watchedAt: now.addingTimeInterval(-60), seconds: 300), now: now)

        // 按剧集 ID 标删应同时命中该剧集下各分集的观看记录，且不影响其它条目。
        let changed = try await store.markDeleted(sourceID: "srv-a", itemID: "series-99", now: now)
        XCTAssertTrue(changed)
        let secondPass = try await store.markDeleted(sourceID: "srv-a", itemID: "series-99", now: now)
        XCTAssertFalse(secondPass, "已标记删除的记录不应重复改写")

        let records = try await store.read(sourceID: "srv-a", now: now)
        let epRecord = try XCTUnwrap(records.first { $0.id == "r1" })
        let movieRecord = try XCTUnwrap(records.first { $0.id == "r2" })
        XCTAssertTrue(epRecord.isDeleted)
        XCTAssertEqual(epRecord.seconds, 600, "标记已删除仍保留历史观影时长统计")
        XCTAssertFalse(movieRecord.isDeleted)

        // 统计层同步透传 isDeleted。
        let stats = MyViewingStatistics(
            history: ServerViewingHistory(sourceID: "srv-a", recordedFrom: day),
            localRecords: records,
            now: now)
        XCTAssertEqual(stats.entries.first { $0.item.id == "ep-1" }?.isDeleted, true)
        XCTAssertEqual(stats.entries.first { $0.item.id == "movie-1" }?.isDeleted, false)

        // 旧版磁盘 JSON 缺少 isDeleted 字段时默认解码为 false。
        let legacyJSON = Data(#"{"id":"legacy","sourceID":"srv-a","item":{"id":"m1","name":"旧片","kind":"movie","genres":[],"cast":[]},"day":0,"watchedAt":0,"seconds":42}"#.utf8)
        let decoded = try JSONDecoder().decode(AppPlaybackRecord.self, from: legacyJSON)
        XCTAssertFalse(decoded.isDeleted)
    }

    func testLocalLibraryEntryRescanCooldownAndGuards() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let completedJob = try JSONDecoder().decode(
            OcpFileLibrary.Job.self,
            from: Data(#"{"jobId":"j1","sourceId":"s1","libraryId":"lib-1","generation":1,"status":"completed","filesFound":10,"directoriesDone":1,"errorCount":0}"#.utf8))
        let runningJob = try JSONDecoder().decode(
            OcpFileLibrary.Job.self,
            from: Data(#"{"jobId":"j2","sourceId":"s1","libraryId":"lib-1","generation":2,"status":"running","filesFound":3,"directoriesDone":0,"errorCount":0}"#.utf8))

        XCTAssertTrue(
            FileLibraryCoordinator.shouldTriggerEntryRescan(
                sourceKind: "localFolder", libraryID: "lib-1", jobs: [completedJob], lastAutoScanAt: nil, now: t0),
            "本地来源首次进库应允许静默增量扫描"
        )
        XCTAssertFalse(
            FileLibraryCoordinator.shouldTriggerEntryRescan(
                sourceKind: "localFolder", libraryID: "lib-1", jobs: [completedJob],
                lastAutoScanAt: t0.addingTimeInterval(-(FileLibraryCoordinator.entryRescanCooldown - 30)), now: t0),
            "冷却期内不应重复扫描"
        )
        XCTAssertTrue(
            FileLibraryCoordinator.shouldTriggerEntryRescan(
                sourceKind: "localFolder", libraryID: "lib-1", jobs: [completedJob],
                lastAutoScanAt: t0.addingTimeInterval(-FileLibraryCoordinator.entryRescanCooldown), now: t0),
            "超过冷却期后应允许再次静默扫描"
        )
        XCTAssertFalse(
            FileLibraryCoordinator.shouldTriggerEntryRescan(
                sourceKind: "localFolder", libraryID: "lib-1", jobs: [runningJob], lastAutoScanAt: nil, now: t0),
            "已有在途扫描任务时不得叠发扫描"
        )
        XCTAssertFalse(
            FileLibraryCoordinator.shouldTriggerEntryRescan(
                sourceKind: "webdav", libraryID: "lib-1", jobs: [], lastAutoScanAt: nil, now: t0),
            "远程 WebDAV 来源不得自动触发进页扫描"
        )
        XCTAssertFalse(
            FileLibraryCoordinator.shouldTriggerEntryRescan(
                sourceKind: "smb", libraryID: "lib-1", jobs: [], lastAutoScanAt: nil, now: t0),
            "远程 SMB 来源不得自动触发进页扫描"
        )
    }
}
