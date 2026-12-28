import CoreModel
import Foundation
import JellyfinKit
import MetadataKit
@testable import OcPlayer
import XCTest

/// 媒体库网格的 stale-while-revalidate：从磁盘恢复的分页必须回源确认一次。
///
/// 反例就是这次修的缺陷：`LibraryView.loadIfNeeded` 只看 `items.isEmpty`，从磁盘
/// 恢复出来的旧页把网络整个跳过，网格于是停在上一次真正取页的那天——服务端删掉的
/// 番剧 / 电影一直挂在媒体库里，只有用户手动下拉刷新才会消失。首页（先磁盘、后
/// 网络）与 Windows 端库页（先 `CachedBrowse` 缓存、随即必发 `BrowsePage`）都不是
/// 这个行为，这是 Apple 端一处孤例。
///
/// 实测（2026-12-27，本机 Jellyfin 12.4.0）：剧集库仍铺着 12-11 抓的 26 部，服务端
/// 只剩 11 部；电影库停在 12-11 的 23 部，服务端 12 部。
@MainActor
final class LibraryPageRevalidationTests: XCTestCase {

    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LibraryRevalidation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "LibraryRevalidation-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
    }

    // MARK: - 夹具

    private func makeApp() async throws -> (AppModel, StubMediaServer) {
        let app = AppModel(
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

    private func descriptor() -> MediaPageDescriptor {
        MediaPageDescriptor(
            parentID: "lib-tv",
            kinds: [.series],
            recursive: true,
            sort: MediaItemsSort(field: .name, ascending: true),
            watchState: .all,
            searchTerm: nil)
    }

    private func series(_ names: String...) -> [MediaItem] {
        names.enumerated().map { MediaItem(id: "s-\($0.offset)", name: $0.element, kind: .series) }
    }

    private func pageItems(_ app: AppModel) -> [String]? {
        app.libraryPages[AppModel.LibraryPageKey(libraryID: "lib-tv", searchTerm: "")]?.items.map(\.name)
    }

    /// 往磁盘页表塞一份「上一次取页」的结果，`fetchedAt` 就是那天。
    private func seedDiskPage(
        _ app: AppModel,
        items: [MediaItem],
        fetchedAt: Date,
        limit: Int = 100
    ) async throws {
        let store = try XCTUnwrap(app.metadata.activeStore)
        let tenant = TenantID(profile: try XCTUnwrap(app.server).profile)
        try await store.savePage(
            MediaItemsPage(items: items, startIndex: 0, totalRecordCount: items.count),
            key: descriptor().key(startIndex: 0, limit: limit),
            tenant: tenant,
            now: fetchedAt)
    }

    // MARK: - 用例

    /// 反例本身：磁盘旧页先上屏，同时必须要求回源确认。
    func testStaleDiskPageIsProjectedAndRequiresRevalidation() async throws {
        let (app, stub) = try await makeApp()
        try await seedDiskPage(
            app, items: series("乱马1/2", "碧蓝之海"),
            fetchedAt: Date().addingTimeInterval(-16 * 24 * 60 * 60))

        let needsRevalidation = await app.hydrateLibraryPage(
            descriptor(), limit: 100, libraryID: "lib-tv")

        XCTAssertTrue(needsRevalidation, "磁盘来源的分页必须回源确认，删掉的番剧才会消失")
        XCTAssertEqual(pageItems(app), ["乱马1/2", "碧蓝之海"], "缓存先上屏，别让用户干等骨架")
        XCTAssertEqual(stub.callCount("itemsPage"), 0, "恢复磁盘页本身不打网络，网络交给随后的静默刷新")
    }

    /// 回源成功后同一会话再进库不重复请求（内存快照在 TTL 内视为已确认）。
    func testRevalidatedPageSkipsSecondRevalidation() async throws {
        let (app, stub) = try await makeApp()
        try await seedDiskPage(
            app, items: series("乱马1/2", "碧蓝之海"),
            fetchedAt: Date().addingTimeInterval(-16 * 24 * 60 * 60))
        stub.itemsPageResult = .success(
            MediaItemsPage(items: series("凡人修仙传"), startIndex: 0, totalRecordCount: 1))

        let first = await app.hydrateLibraryPage(descriptor(), limit: 100, libraryID: "lib-tv")
        XCTAssertTrue(first)
        let refreshed = try await app.metadata.refreshPage(
            descriptor(), startIndex: 0, limit: 100)
        XCTAssertEqual(try XCTUnwrap(refreshed).value.items.map(\.name), ["凡人修仙传"])

        // 模拟视图重建：只剩仓储内存，视图投影没了。
        app.libraryPages = [:]
        let second = await app.hydrateLibraryPage(descriptor(), limit: 100, libraryID: "lib-tv")

        XCTAssertFalse(second, "会话内已确认过的分页不该再回源")
        XCTAssertEqual(pageItems(app), ["凡人修仙传"])
    }

    /// 长时间挂着的 App 同样会漂：内存快照过了 TTL 也要回源。
    func testMemoryPageOlderThanTTLRequiresRevalidation() async throws {
        let (app, stub) = try await makeApp()
        stub.itemsPageResult = .success(
            MediaItemsPage(items: series("凡人修仙传"), startIndex: 0, totalRecordCount: 1))
        _ = try await app.metadata.refreshPage(descriptor(), startIndex: 0, limit: 100)
        app.libraryPages = [:]

        let needsRevalidation = await app.hydrateLibraryPage(
            descriptor(), limit: 100, libraryID: "lib-tv",
            now: Date().addingTimeInterval(AppModel.libraryPageFreshness + 60))

        XCTAssertTrue(needsRevalidation, "超过 freshness 的内存分页同样要回源确认")
    }

    /// 会话内已有的投影不被磁盘旧版本盖回去（下拉刷新 / 详情返回那两条路）。
    func testExistingProjectionIsNotOverwrittenByDiskPage() async throws {
        let (app, _) = try await makeApp()
        try await seedDiskPage(
            app, items: series("乱马1/2"), fetchedAt: Date().addingTimeInterval(-24 * 60 * 60))
        app.cacheLibraryPage(
            AppModel.LibraryPage(
                items: series("凡人修仙传"), totalCount: 1, nextStartIndex: 1, lastPageWasFull: false),
            for: "lib-tv")

        let needsRevalidation = await app.hydrateLibraryPage(
            descriptor(), limit: 100, libraryID: "lib-tv")

        XCTAssertFalse(needsRevalidation)
        XCTAssertEqual(pageItems(app), ["凡人修仙传"], "内存投影优先，磁盘旧页不得回灌")
    }

    /// 没有缓存时不额外要求回源：正常加载路径本来就会请求。
    func testMissingCacheDoesNotRequestRevalidation() async throws {
        let (app, _) = try await makeApp()

        let needsRevalidation = await app.hydrateLibraryPage(
            descriptor(), limit: 100, libraryID: "lib-tv")

        XCTAssertFalse(needsRevalidation)
        XCTAssertNil(pageItems(app))
    }
}
