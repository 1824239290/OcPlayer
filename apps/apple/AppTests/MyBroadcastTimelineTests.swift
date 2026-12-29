import BangumiKit
import CoreModel
import Foundation
import XCTest
@testable import OcPlayer

final class MyBroadcastTimelineTests: XCTestCase {
    private var now: Date { MyBroadcastSchedule.date("2026-11-07T10:00:00Z")! }
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return value
    }
    private func subject(_ id: Int, _ name: String = "测试番剧") -> BangumiSubjectDTO {
        .init(id: id, nameCN: name, type: .anime)
    }
    private func record(_ id: Int, title: String = "测试番剧", broadcast: String = "R/2026-10-03T15:00:00Z/P7D",
                        end: String? = nil, type: String = "tv", extraSites: [MyBroadcastRecord.Site] = []) -> MyBroadcastRecord {
        .init(title: title, type: type, begin: "2026-10-03T15:00:00Z", broadcast: broadcast, end: end,
              sites: [.init(site: "bangumi", id: String(id))] + extraSites)
    }
    private func days(_ ids: [Int], weekday: Int = 6) -> [BangumiCalendarDayDTO] {
        [.init(weekday: .init(en: "", cn: "", ja: "", id: weekday), items: ids.map { .init(id: $0) })]
    }
    private func media(_ id: String = "local", _ name: String = "测试番剧") -> MediaItem {
        .init(id: id, name: name, kind: .series, childCount: 1)
    }

    func testIntersectionRequiresWatchingOnAirAndLibraryAvailability() {
        let entries = MyBroadcastTimeline.build(watching: [subject(1), subject(2), subject(3, "不在库")],
                                               calendar: days([1, 3, 4]), records: [record(1), record(2), record(3, title: "不在库"), record(4)],
                                               library: [media()], links: [:], now: now)
        XCTAssertEqual(entries.map(\.id), [1])
    }

    func testEndedFutureAndOneShotProgramsAreExcluded() {
        var future = record(2)
        future.begin = "2027-01-01T00:00:00Z"
        let entries = MyBroadcastTimeline.build(watching: (1...5).map { subject($0) }, calendar: days(Array(1...5)),
                                               records: [record(1, end: "2026-11-01T00:00:00Z"), future,
                                                         record(3, broadcast: "R/2026-10-03T15:00:00Z/P0D"),
                                                         record(4, type: "movie"), record(5)],
                                               library: [media()], links: [:], now: now)
        XCTAssertEqual(entries.map(\.id), [5])
    }

    func testUnknownTimeRetainsOnlyConfirmedOnAirIntersection() {
        let entries = MyBroadcastTimeline.build(watching: [subject(1)], calendar: days([1]), records: [],
                                               library: [media()], links: [:], now: now)
        let occurrences = MyBroadcastTimeline.occurrences(entries, weekday: 6, now: now, calendar: calendar)
        XCTAssertEqual(occurrences.count, 1)
        XCTAssertNil(occurrences.first?.date)
        XCTAssertEqual(occurrences.first?.subtitle(calendar: calendar), "更新时间待定")
    }

    func testLocalTimeOrderingPlacesUnknownLast() {
        let entries = MyBroadcastTimeline.build(watching: [subject(1), subject(2), subject(3)], calendar: days([1, 2, 3]),
                                               records: [record(1, broadcast: "R/2026-10-03T15:00:00Z/P7D"),
                                                         record(2, broadcast: "R/2026-10-03T12:00:00Z/P7D")],
                                               library: [media()], links: [:], now: now)
        let occurrences = MyBroadcastTimeline.occurrences(entries, weekday: 6, now: now, calendar: calendar)
        XCTAssertEqual(occurrences.map(\.id), [2, 1, 3])
        XCTAssertEqual(occurrences.first?.subtitle(calendar: calendar), "20:00 更新")
    }

    func testJapaneseMidnightMovesToCorrectLocalWeekday() {
        let schedule = MyBroadcastSchedule("R/2026-10-04T00:30:00+09:00/P7D", end: nil)!
        let entry = MyBroadcastEntry(subject: subject(1), mediaID: "local", weekday: 7, schedule: schedule)
        let saturday = MyBroadcastTimeline.occurrences([entry], weekday: 6, now: now, calendar: calendar)
        XCTAssertEqual(saturday.first?.subtitle(calendar: calendar), "23:30 更新")
        XCTAssertTrue(MyBroadcastTimeline.occurrences([entry], weekday: 7, now: now, calendar: calendar).isEmpty)
    }

    func testDailyMonthlyAndEndBoundaries() {
        let daily = MyBroadcastSchedule("R/2026-10-03T12:00:00Z/P1D", end: nil)!
        XCTAssertNotNil(daily.occurrence(on: now, calendar: calendar))
        let monthly = MyBroadcastSchedule("R/2026-10-07T12:00:00Z/P1M", end: nil)!
        XCTAssertNotNil(monthly.occurrence(on: now, calendar: calendar))
        XCTAssertNil(monthly.occurrence(on: now.addingTimeInterval(86_400), calendar: calendar))
        let ended = MyBroadcastSchedule("R/2026-10-03T15:00:00Z/P7D", end: "2026-11-07T14:00:00Z")!
        XCTAssertNil(ended.occurrence(on: now, calendar: calendar))
        XCTAssertNil(MyBroadcastSchedule("R/2026-10-03T15:00:00Z/P0D", end: nil))
        XCTAssertNil(MyBroadcastSchedule("invalid", end: nil))
    }

    func testExplicitLinkOverridesTitleButConflictingLinkDoesNotFallback() {
        XCTAssertEqual(MyBroadcastTimeline.match(subject: subject(1), record: nil, library: [media("local", "别名")],
                                                 links: ["local": 1])?.id, "local")
        XCTAssertNil(MyBroadcastTimeline.match(subject: subject(1), record: nil, library: [media()], links: ["local": 2]))
    }

    func testTmdbSeasonRequiresThatSeasonToExist() {
        let rec = record(1, extraSites: [.init(site: "tmdb", id: "tv/123/season/2")])
        let parent = MediaItem(id: "series", name: "测试番剧", kind: .series, childCount: 1, tmdbID: "123")
        let first = MediaItem(id: "s1", name: "Season 1", kind: .season, seriesID: "series", seasonNumber: 1, childCount: 12)
        let second = MediaItem(id: "s2", name: "Season 2", kind: .season, seriesID: "series", seasonNumber: 2,
                               childCount: 1, tmdbID: "98765")
        XCTAssertNil(MyBroadcastTimeline.match(subject: subject(1), record: rec, library: [parent, first], links: [:]))
        XCTAssertEqual(MyBroadcastTimeline.match(subject: subject(1), record: rec, library: [parent, first, second], links: [:])?.id, "s2")
    }

    func testAliasesMatchExactlyWithoutStrippingSeasonNames() {
        let rec = MyBroadcastRecord(title: "日本語の作品", titleTranslate: ["zh-Hant": ["測試番劇"]], type: "tv", sites: [])
        XCTAssertNotNil(MyBroadcastTimeline.match(subject: subject(1, "日本語の作品"), record: rec, library: [media()], links: [:]))
        XCTAssertNil(MyBroadcastTimeline.match(subject: subject(1, "测试番剧 第二季"), record: nil, library: [media()], links: [:]))
        XCTAssertNil(MyBroadcastTimeline.match(subject: subject(1), record: nil,
                                               library: [.init(id: "empty", name: "测试番剧", kind: .series, childCount: 0)], links: [:]))
    }

    func testAllMatchingProgramsRemainVisibleBeyondTwelveAndDuplicatesCollapse() {
        let subjects = (1...20).map { subject($0) }
        let entries = MyBroadcastTimeline.build(watching: subjects + [subject(1)], calendar: days(Array(1...20)),
                                               records: [], library: [media()], links: [:], now: now)
        XCTAssertEqual(entries.count, 20)
        XCTAssertEqual(MyBroadcastTimeline.occurrences(entries, weekday: 6, now: now, calendar: calendar).count, 20)
    }

    func testCompactedDatasetExcludesInactiveIDsWithoutRetainingFullRecords() {
        let activeRecord = record(1, extraSites: [
            .init(site: "tmdb", id: "tv/42"),
            .init(site: "bilibili", id: "99999")
        ])
        let endedRecord = record(2, title: "已完结", end: "2026-10-01T00:00:00Z")
        let movieRecord = record(3, title: "剧场版", type: "movie")
        let oneShotRecord = record(4, title: "一次性", broadcast: "R/2026-10-03T15:00:00Z/P0D")
        let dataset = MyBroadcastDataset.compact(records: [activeRecord, endedRecord, movieRecord, oneShotRecord], now: now)
        XCTAssertEqual(dataset.items.map(\.subjectID), [1])
        XCTAssertEqual(dataset.items.first?.sites.map(\.site), ["bangumi", "tmdb"])
        XCTAssertEqual(dataset.inactiveSubjectIDs, [2, 3, 4])

        let entries = MyBroadcastTimeline.build(
            watching: [subject(1), subject(2, "已完结"), subject(3, "剧场版"), subject(4, "一次性")],
            calendar: days([1, 2, 3, 4]),
            records: dataset.items,
            inactiveSubjectIDs: dataset.inactiveSubjectIDs,
            library: [media("m1", "测试番剧"), media("m2", "已完结"), media("m3", "剧场版"), media("m4", "一次性")],
            links: [:],
            now: now
        )
        XCTAssertEqual(entries.map(\.id), [1])
    }
}

@MainActor
final class MyBroadcastDataStoreTests: XCTestCase {
    func testPublicDataDownloadIsCachedAndSurvivesOfflineRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory); MockURLProtocol.handler = nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let bytes = Data(#"{"items":[{"title":"作品","type":"tv","begin":"2026-10-03T15:00:00Z","broadcast":"R/2026-10-03T15:00:00Z/P7D","end":"","sites":[{"site":"bangumi","id":"42"}]}]}"#.utf8)
        MockURLProtocol.handler = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, bytes)
        }
        let store = MyBroadcastDataStore(directory: directory, session: session)
        let now = Date()
        let first = try await store.load(now: now)
        XCTAssertEqual(first.first?.subjectID, 42)
        MockURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        let cached = try await store.load(now: now.addingTimeInterval(60))
        XCTAssertEqual(cached, first)
        let relaunched = MyBroadcastDataStore(directory: directory, session: session)
        let offline = try await relaunched.load(now: now.addingTimeInterval(7 * 3_600))
        XCTAssertEqual(offline, first)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            var value: Int { lock.withLock { _value } }
            func increment() { lock.withLock { _value += 1 } }
        }
        let attempts = Counter()
        MockURLProtocol.handler = { _ in
            attempts.increment()
            Thread.sleep(forTimeInterval: 0.1)
            throw URLError(.notConnectedToInternet)
        }
        let expired = now.addingTimeInterval(13 * 3_600)
        async let a = relaunched.loadDataset(now: expired, forceRefresh: true)
        async let b = relaunched.loadDataset(now: expired, forceRefresh: true)
        let concurrent = try await (a, b)
        XCTAssertEqual(concurrent.0.items, first)
        XCTAssertEqual(concurrent.1.items, first)
        XCTAssertEqual(attempts.value, MyBroadcastDataStore.defaultSourceURLs.count)
    }

    func testLegacySnapshotMigratesOfflineToCompactFormat() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory); MockURLProtocol.handler = nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        struct LegacyDiskSnapshot: Encodable {
            var fetchedAt: Date
            var items: [MyBroadcastRecord]
        }
        let t0 = MyBroadcastSchedule.date("2026-11-07T10:00:00Z")!
        let legacyItems = [
            MyBroadcastRecord(
                title: "活跃番剧",
                type: "tv",
                begin: "2026-10-03T15:00:00Z",
                broadcast: "R/2026-10-03T15:00:00Z/P7D",
                end: "",
                sites: [
                    .init(site: "bangumi", id: "42"),
                    .init(site: "tmdb", id: "tv/100"),
                    .init(site: "bilibili", id: "999")
                ]
            ),
            MyBroadcastRecord(
                title: "已完结老番",
                type: "tv",
                begin: "2020-01-01T15:00:00Z",
                broadcast: "R/2020-01-01T15:00:00Z/P7D",
                end: "2020-04-01T00:00:00Z",
                sites: [.init(site: "bangumi", id: "99")]
            ),
            MyBroadcastRecord(
                title: "剧场版",
                type: "movie",
                begin: "2026-10-03T15:00:00Z",
                broadcast: nil,
                end: nil,
                sites: [.init(site: "bangumi", id: "100")]
            )
        ]
        let fileURL = directory.appending(path: "bangumi-data.json")
        let encoded = try JSONEncoder().encode(LegacyDiskSnapshot(fetchedAt: t0, items: legacyItems))
        try encoded.write(to: fileURL, options: .atomic)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        MockURLProtocol.handler = { _ in
            XCTFail("Legacy offline migration should not make network requests within freshness window")
            throw URLError(.notConnectedToInternet)
        }

        let store = MyBroadcastDataStore(directory: directory, session: session)
        let migrated = try await store.loadDataset(now: t0.addingTimeInterval(2 * 3_600))
        XCTAssertEqual(migrated.items.map(\.subjectID), [42])
        XCTAssertEqual(migrated.items.first?.sites.map(\.site), ["bangumi", "tmdb"])
        XCTAssertEqual(migrated.inactiveSubjectIDs, [99, 100])

        let rewritten = try Data(contentsOf: fileURL)
        let rawObject = try XCTUnwrap(JSONSerialization.jsonObject(with: rewritten) as? [String: Any])
        XCTAssertEqual(rawObject["version"] as? Int, 2)
        XCTAssertEqual(rawObject["inactiveSubjectIDs"] as? [Int], [99, 100])

        let relaunched = MyBroadcastDataStore(directory: directory, session: session)
        let reloaded = try await relaunched.loadDataset(now: t0.addingTimeInterval(3 * 3_600))
        XCTAssertEqual(reloaded, migrated)
    }

    func testETag304StaleWhileRevalidateFallbackCooldownAndEntryCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory); MockURLProtocol.handler = nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let primary = URL(string: "https://primary.example/data.json")!
        let fallback = URL(string: "https://fallback.example/data.json")!
        let v1 = Data(#"{"items":[{"title":"作品A","type":"tv","begin":"2026-10-03T15:00:00Z","broadcast":"R/2026-10-03T15:00:00Z/P7D","end":"","sites":[{"site":"bangumi","id":"42"},{"site":"bilibili","id":"123"}]},{"title":"旧番","type":"tv","begin":"2020-01-01T15:00:00Z","broadcast":"R/2020-01-01T15:00:00Z/P7D","end":"2020-04-01T15:00:00Z","sites":[{"site":"bangumi","id":"99"}]}]}"#.utf8)
        let v2 = Data(#"{"items":[{"title":"作品A","type":"tv","begin":"2026-10-03T15:00:00Z","broadcast":"R/2026-10-03T15:00:00Z/P7D","end":"","sites":[{"site":"bangumi","id":"42"}]},{"title":"作品B","type":"web","begin":"2026-10-04T12:00:00Z","broadcast":"R/2026-10-04T12:00:00Z/P7D","end":"","sites":[{"site":"bangumi","id":"43"}]}]}"#.utf8)

        final class MockState: @unchecked Sendable {
            private let lock = NSLock()
            private var _requestCount = 0
            private var _lastIfNoneMatch: String?
            private var _mode = "fallback-v1"

            var requestCount: Int { lock.withLock { _requestCount } }
            var lastIfNoneMatch: String? { lock.withLock { _lastIfNoneMatch } }
            func setMode(_ value: String) { lock.withLock { _mode = value } }
            func recordRequest(ifNoneMatch: String?) -> String {
                lock.withLock {
                    _requestCount += 1
                    _lastIfNoneMatch = ifNoneMatch
                    return _mode
                }
            }
        }
        let state = MockState()
        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            let ifNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")
            let currentMode = state.recordRequest(ifNoneMatch: ifNoneMatch)

            if currentMode == "fallback-v1" {
                if request.url == primary {
                    return (HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
                }
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"v1\""])!, v1)
            }
            if currentMode == "304" {
                if request.url == primary {
                    return (HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
                }
                if ifNoneMatch != "\"v1\"" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
                }
                return (HTTPURLResponse(url: request.url!, statusCode: 304, httpVersion: nil, headerFields: ["ETag": "\"v1\""])!, Data())
            }
            if currentMode == "swr-v2" {
                Thread.sleep(forTimeInterval: 0.05)
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"v2\""])!, v2)
            }
            throw URLError(.notConnectedToInternet)
        }

        final class NotificationCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            var count: Int { lock.withLock { _count } }
            func increment() { lock.withLock { _count += 1 } }
        }
        let updateNotifications = NotificationCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: MyBroadcastDataStore.didUpdateNotification,
            object: nil,
            queue: .main
        ) { _ in
            updateNotifications.increment()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let store = MyBroadcastDataStore(
            directory: directory,
            session: session,
            sourceURLs: [primary, fallback],
            freshnessInterval: 12 * 3_600,
            failureCooldown: 15 * 60,
            attemptTimeout: 5
        )
        let t0 = MyBroadcastSchedule.date("2026-11-07T10:00:00Z")!

        // 1. 主源失败自动回退备选源，并精简已完结条目到 inactiveSubjectIDs（首次冷拉取不发更新通知）。
        let initial = try await store.loadDataset(now: t0)
        XCTAssertEqual(initial.items.map(\.subjectID), [42])
        XCTAssertEqual(initial.items.first?.sites.map(\.site), ["bangumi"])
        XCTAssertEqual(initial.inactiveSubjectIDs, [99])
        await Task.yield()
        XCTAssertEqual(updateNotifications.count, 0)

        // 2. 过期后强制刷新发送 ETag，收到 304 续命且保留数据、不发更新通知。
        state.setMode("304")
        let renewed = try await store.loadDataset(now: t0.addingTimeInterval(13 * 3_600), forceRefresh: true)
        XCTAssertEqual(renewed, initial)
        XCTAssertEqual(state.lastIfNoneMatch, "\"v1\"")
        await Task.yield()
        XCTAssertEqual(updateNotifications.count, 0)

        // 3. Stale-While-Revalidate：过期非强制读取立即返回旧数据，后台静默更新生效并发送更新通知。
        state.setMode("swr-v2")
        let staleImmediate = try await store.loadDataset(now: t0.addingTimeInterval(26 * 3_600), forceRefresh: false)
        XCTAssertEqual(staleImmediate.items.map(\.subjectID), [42])
        await store.waitForBackgroundRefresh()
        let updated = try await store.loadDataset(now: t0.addingTimeInterval(26 * 3_600 + 5), forceRefresh: false)
        XCTAssertEqual(updated.items.map(\.subjectID), [42, 43])
        let deadline = Date().addingTimeInterval(1)
        while updateNotifications.count < 1, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(updateNotifications.count, 1)

        // 4. 全源失败进入 15 分钟冷却期，冷却期内不再重复发起网络请求。
        state.setMode("down")
        _ = try await store.loadDataset(now: t0.addingTimeInterval(40 * 3_600), forceRefresh: false)
        await store.waitForBackgroundRefresh()
        let countAfterFailure = state.requestCount
        _ = try await store.loadDataset(now: t0.addingTimeInterval(40 * 3_600 + 300), forceRefresh: false)
        await store.waitForBackgroundRefresh()
        XCTAssertEqual(state.requestCount, countAfterFailure)

        // 5. MyBroadcastEntryCache 跨实例读写并按当前在看列表过滤。
        let entryCache = MyBroadcastEntryCache(directory: directory)
        let entryA = MyBroadcastEntry(subject: .init(id: 42, nameCN: "作品A", type: .anime), mediaID: "m1", weekday: 6, schedule: nil)
        let entryB = MyBroadcastEntry(subject: .init(id: 43, nameCN: "作品B", type: .anime), mediaID: "m2", weekday: 7, schedule: nil)
        await entryCache.save([entryA, entryB], key: "scope-1")
        let relaunchedCache = MyBroadcastEntryCache(directory: directory)
        let restored = await relaunchedCache.read(key: "scope-1", allowedSubjectIDs: [42])
        XCTAssertEqual(restored, [entryA])
    }
}
