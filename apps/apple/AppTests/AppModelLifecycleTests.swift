import AppDesignKit
import CoreModel
@testable import OcPlayer
import XCTest

@MainActor
final class AppModelLifecycleTests: XCTestCase {
    func testSignOutClearsNavPathsAndPlayerSession() {
        let app = AppModel()
        app.phase = .ready
        app.setNavPath([.detail(MediaItem(id: "series-1", name: "测试剧", kind: .series))], for: .home)
        app.presentedPlayer = PlaybackRequest(title: "ep", uri: "/tmp/a.mkv")
        app.playbackPreparation = .loading(title: "ep")
        app.handleStackPathChange([.detail(MediaItem(id: "m1", name: "电影", kind: .movie))])

        app.signOut()

        XCTAssertTrue(app.navPath(for: .home).isEmpty)
        XCTAssertNil(app.presentedPlayer)
        XCTAssertNil(app.playbackPreparation)
        XCTAssertTrue(app.path.isEmpty)
        XCTAssertEqual(app.phase, .onboarding)
        XCTAssertEqual(app.selectedSection, .home)
    }

    func testReconnectFlowClearsNavPaths() {
        let app = AppModel()
        app.phase = .ready
        app.setNavPath([.detail(MediaItem(id: "series-2", name: "另一部", kind: .series))], for: .my)
        app.handleStackPathChange([.detail(MediaItem(id: "m2", name: "电影2", kind: .movie))])

        app.reconnectFlow()

        XCTAssertTrue(app.navPath(for: .my).isEmpty)
        XCTAssertTrue(app.path.isEmpty)
        XCTAssertEqual(app.phase, .onboarding)
        XCTAssertEqual(app.selectedSection, .home)
    }

    /// 回归（僵尸 server）：401 之后磁盘 token 已删、内存 `server` 实例却还活着。
    /// `reconnectFlow` 必须走**完整**会话重置，否则用户点「先不登录」进 `.ready`
    /// 时首页会因为 `server != nil` 渲染旧服务器的数据，随即被下一个 401 再拉回
    /// 登录页——进不去「本地播放」。
    func testReconnectFlowDropsServerAndSessionScopedCaches() {
        let app = AppModel()
        app.phase = .ready
        app.server = StubMediaServer()
        app.libraries = [MediaLibrary(id: "lib-1", name: "电影", collectionType: .movies)]
        app.home = AppModel.HomeData(resume: [MediaItem(id: "ep-1", name: "第一集", kind: .episode)])
        app.cacheLibraryPage(
            AppModel.LibraryPage(items: [MediaItem(id: "m1", name: "电影", kind: .movie)], totalCount: 1),
            for: "lib-1")
        app.pushWindowAmbience(
            id: UUID(),
            WindowAmbience(url: URL(string: "https://old.example/a.jpg"), authHeader: "Bearer old"))
        app.pendingMoviePilotQuery = "旧服务器的搜索词"

        app.reconnectFlow()

        XCTAssertNil(app.server, "内存里的 server 必须一起丢掉，否则会渲染旧服务器首页")
        XCTAssertTrue(app.libraries.isEmpty)
        XCTAssertTrue(app.home.resume.isEmpty)
        XCTAssertNil(app.metadata.repositoryIfReady, "会话重置必须卸载旧服务器的数据仓储")
        XCTAssertNil(app.windowAmbience, "氛围图带着旧服务器的 authHeader")
        XCTAssertNil(app.pendingMoviePilotQuery)
        XCTAssertEqual(app.phase, .onboarding)
    }

    /// 回归（孤儿关键词）：`openMoviePilotSearch` 必须**先确认分区切得过去、再放词**。
    ///
    /// 两段式转场途中 `beginRouteExit` 会丢弃调用（`guard !routeExiting`）。早先
    /// 详情页（Bangumi 与 Jellyfin 两处）都是「先写 `pendingMoviePilotQuery`
    /// 再 `switchSection`」，那次被丢弃的点击会留下一个没人消费的关键词：分区没切、
    /// 词还在，用户下次自己进 MoviePilot 时会莫名发起一次他并没有要求的搜索。
    #if os(macOS)
    func testOpenMoviePilotSearchLeavesNoOrphanQueryWhenSwitchIsDropped() {
        let app = AppModel()
        app.phase = .ready
        app.isCompact = false
        app.reduceMotion = false

        // 第一次点击：真正发起（转场开始，routeExiting 置真）。
        XCTAssertTrue(app.openMoviePilotSearch("第一次"))
        XCTAssertEqual(app.pendingMoviePilotQuery, "第一次")

        // 转场尚未结束时的第二次点击：被丢弃，且**不许**留下关键词残留。
        app.pendingMoviePilotQuery = nil          // 模拟首页已消费
        XCTAssertFalse(app.openMoviePilotSearch("被丢弃的那次"))
        XCTAssertNil(
            app.pendingMoviePilotQuery,
            "切换被丢弃时不能留下孤儿关键词——用户下次自己进分区会莫名搜这个")
    }

    #else
    func testRapidMoviePilotSearchUsesTheLatestQuery() {
        let app = AppModel()
        app.phase = .ready
        app.setCompact(true)
        XCTAssertTrue(app.openMoviePilotSearch("第一次"))
        XCTAssertTrue(app.openMoviePilotSearch("最后一次"))
        XCTAssertEqual(app.selectedSection, .my)
        XCTAssertEqual(app.pendingMoviePilotQuery, "最后一次")
        XCTAssertFalse(app.routeExiting)
    }
    #endif

    /// 已打开资源管理时仍接受关键词，且不再压入重复页面。
    @MainActor
    func testOpenMoviePilotSearchWorksWhenAlreadyOnMoviePilotPage() {
        let app = AppModel()
        app.phase = .ready
        app.reduceMotion = true
        XCTAssertTrue(app.openMoviePilot())

        XCTAssertTrue(app.openMoviePilotSearch("  芙莉莲  "))
        XCTAssertEqual(
            app.pendingMoviePilotQuery, "芙莉莲",
            "关键词要 trim；页面已打开时也必须排进队列")
        XCTAssertEqual(app.path, [.moviepilotHome])
    }

    func testMoviePilotEntryUsesMyStackAndReturnsToOverview() {
        for compact in [false, true] {
            let app = AppModel()
            app.phase = .ready
            app.reduceMotion = true
            app.setCompact(compact)
            app.setNavPath([.bangumiCalendar], for: .home)
            XCTAssertTrue(app.openMoviePilot())
            XCTAssertEqual(app.selectedSection, .my)
            XCTAssertEqual(compact ? app.navPath(for: .my) : app.path, [.moviepilotHome])
            XCTAssertEqual(app.navPath(for: .home), [.bangumiCalendar])
            XCTAssertTrue(app.openMoviePilotSearch("新搜索"))
            XCTAssertEqual(compact ? app.navPath(for: .my) : app.path, [.moviepilotHome])
            app.back()
            XCTAssertTrue((compact ? app.navPath(for: .my) : app.path).isEmpty)
            XCTAssertEqual(app.selectedSection, .my)
        }
    }

    func testMoviePilotEntryPreservesMySourcePageAndAvoidsDuplicateDestination() {
        let app = AppModel()
        app.phase = .ready
        app.reduceMotion = true
        app.selectedSection = .my
        app.openBangumiCalendar()
        XCTAssertTrue(app.openMoviePilot())
        XCTAssertEqual(app.path, [.bangumiCalendar, .moviepilotHome])
        app.openBangumiProfile()
        XCTAssertTrue(app.openMoviePilot())
        XCTAssertEqual(app.path, [.bangumiCalendar, .moviepilotHome])
        app.back()
        XCTAssertEqual(app.path, [.bangumiCalendar])
    }

    /// 空关键词不排入队列（避免整块入口消失后仍留下一个 `""` 触发一次空搜索）。
    @MainActor
    func testOpenMoviePilotSearchRejectsBlankQuery() {
        let app = AppModel()
        app.phase = .ready
        app.selectedSection = .my

        XCTAssertFalse(app.openMoviePilotSearch("   "))
        XCTAssertNil(app.pendingMoviePilotQuery)
    }

    /// 回归（声明被覆盖丢失）：详情页（声明 D）呈现资源搜索页（声明 R）后返回，
    /// 单值声明会被 R 的 onDisappear 清成 nil，D 已被覆盖、详情页不会再补发——
    /// 返回详情页背景照样丢。声明必须按栈恢复：离屏摘掉自己的条目、栈顶回到 D。
    func testWindowAmbienceStackRestoresCoveredDeclarationAfterPresentedDismiss() {
        let app = AppModel()
        let detailEntry = UUID()
        let resourceEntry = UUID()
        let detail = WindowAmbience(url: URL(string: "https://srv/detail.jpg"), authHeader: "Bearer a")
        let resource = WindowAmbience(url: URL(string: "https://srv/resource.jpg"), authHeader: "Bearer a")

        app.pushWindowAmbience(id: detailEntry, detail)
        XCTAssertEqual(app.windowAmbience, detail)
        app.pushWindowAmbience(id: resourceEntry, resource)
        XCTAssertEqual(app.windowAmbience, resource)

        // 资源搜索页返回：摘自己的条目，详情页的声明回到栈顶。
        app.removeWindowAmbience(id: resourceEntry)
        XCTAssertEqual(app.windowAmbience, detail)

        // 声明晚到 / 变化（详情页底图就绪才发）：原位换新，不得新增条目。
        let updated = WindowAmbience(url: URL(string: "https://srv/detail-v2.jpg"), authHeader: "Bearer a")
        app.updateWindowAmbience(id: detailEntry, updated)
        XCTAssertEqual(app.windowAmbience, updated)

        // 详情页离屏：栈空，整窗层回落到首页轮播。
        app.removeWindowAmbience(id: detailEntry)
        XCTAssertNil(app.windowAmbience)
    }

    /// 无氛围页（url 为空的声明）也占一层：详情页（有声明的）上呈现无 backdrop
    /// 的详情页时，整窗层不能漏出前者的氛围；它离屏后声明照常恢复。
    func testWindowAmbienceNilEntryCoversPreviousDeclaration() {
        let app = AppModel()
        let detailEntry = UUID()
        let detail = WindowAmbience(url: URL(string: "https://srv/d.jpg"), authHeader: nil)
        app.pushWindowAmbience(id: detailEntry, detail)

        let noBackdropEntry = UUID()
        app.pushWindowAmbience(id: noBackdropEntry, nil)
        XCTAssertNil(app.windowAmbience, "无氛围声明要盖住下层的声明")

        app.removeWindowAmbience(id: noBackdropEntry)
        XCTAssertEqual(app.windowAmbience, detail)
    }

    /// 回归：呈现式页面（`navigationDestination(isPresented:)`，如下载管理 /
    /// 管理服务器）**不在 `path` 上**，返回键若调 `back()` 会被 `guard !path.isEmpty`
    /// 整个吞掉——常规布局下就是「点了没反应」。这类页面必须走对称的 `popPresented`。
    func testPopPresentedDismissesWhileBackIsNoOpOnEmptyStack() {
        let app = AppModel()
        // 直切落地，省掉 0.45s 淡出等待（两段式的时序由 Motion token 保证）。
        app.reduceMotion = true
        app.phase = .ready

        app.back()
        XCTAssertTrue(app.path.isEmpty, "空栈上 back() 是空操作——正是呈现式页面踩的坑")

        var dismissed = false
        app.popPresented { dismissed = true }

        XCTAssertTrue(dismissed, "呈现式页面的返回必须真的关掉落地开关")
        XCTAssertFalse(app.routeExiting, "落地后不得留着退场态，否则整页卡在半透明")
    }

    /// 回归：compact（iPhone / iPad Tab）布局下 push 必须落到**当前 Tab 的独立栈**
    /// （`navPaths.<tab>`），落进常规布局的共享 `path` 等于点了没反应——Bangumi
    /// 「个人主页 / 每日放送」两个 toolbar 按钮是这条链最显性的探针。
    func testCompactPushLandsInTheSelectedTabsOwnStack() {
        let app = AppModel()
        app.reduceMotion = true   // 两段式直切落地，不等 0.45s 淡出
        app.setCompact(true)
        app.selectedSection = .my

        app.openBangumiProfile()
        app.openBangumiCalendar()

        XCTAssertEqual(app.navPath(for: .my).count, 2, "两个入口都必须进 Bangumi Tab 自己的栈")
        XCTAssertTrue(app.path.isEmpty, "compact 下共享栈不得被写入（只写不读 = 死按钮）")
    }

    #if os(macOS)
    func testCompactPushAndBackWaitForFadeAndPreserveOtherTabs() async throws {
        let app = AppModel()
        app.setCompact(true)
        app.selectedSection = .my
        app.setNavPath([.bangumiCalendar], for: .home)

        app.openBangumiProfile()
        XCTAssertTrue(app.routeExiting)
        XCTAssertTrue(app.navPath(for: .my).isEmpty, "淡出完成前不应启动系统 push")
        app.openBangumiCalendar() // 退场中重复点击必须被忽略。
        try await waitForRouteLanding(app)
        XCTAssertEqual(app.navPath(for: .my), [.bangumiProfile])

        app.back()
        XCTAssertTrue(app.routeExiting)
        XCTAssertEqual(app.navPath(for: .my), [.bangumiProfile], "返回先淡出，再弹栈")
        try await waitForRouteLanding(app)
        XCTAssertTrue(app.navPath(for: .my).isEmpty)
        XCTAssertEqual(app.navPath(for: .home), [.bangumiCalendar])
        XCTAssertTrue(app.path.isEmpty)
    }

    func testCompactTabSwitchWaitsForFadeAndKeepsEachStack() async throws {
        let app = AppModel()
        app.setCompact(true)
        app.setNavPath([.bangumiCalendar], for: .home)
        app.setNavPath([.bangumiProfile], for: .my)

        XCTAssertTrue(app.switchSection(.my))
        XCTAssertEqual(app.selectedSection, .home)
        XCTAssertTrue(app.routeExiting)
        XCTAssertFalse(app.switchSection(.settings), "淡出中第二次切换不能覆盖落点")
        try await waitForRouteLanding(app)

        XCTAssertEqual(app.selectedSection, .my)
        XCTAssertEqual(app.navPath(for: .home), [.bangumiCalendar])
        XCTAssertEqual(app.navPath(for: .my), [.bangumiProfile])
    }

    func testCompactSystemPopAndPresentedPagesUseSharedFade() async throws {
        let app = AppModel()
        app.setCompact(true)
        app.selectedSection = .my
        app.setNavPath([.bangumiProfile, .bangumiCalendar], for: .my)

        app.handleNavPathChange([.bangumiProfile], for: .my)
        XCTAssertEqual(app.navPath(for: .my).count, 2)
        XCTAssertTrue(app.routeExiting)
        try await waitForRouteLanding(app)
        XCTAssertEqual(app.navPath(for: .my), [.bangumiProfile])

        var presented = false
        app.pushPresented { presented = true }
        XCTAssertFalse(presented)
        try await waitForRouteLanding(app)
        XCTAssertTrue(presented)
        app.popPresented { presented = false }
        XCTAssertTrue(presented)
        try await waitForRouteLanding(app)
        XCTAssertFalse(presented)
    }

    #else
    func testCompactNavigationLandsImmediatelyAndPreservesOtherStacks() {
        let app = AppModel()
        app.setCompact(true)
        app.selectedSection = .my
        app.setNavPath([.bangumiCalendar], for: .home)
        app.openBangumiProfile()
        app.openBangumiCalendar()
        XCTAssertEqual(app.navPath(for: .my), [.bangumiProfile, .bangumiCalendar])
        XCTAssertFalse(app.routeExiting)
        app.handleNavPathChange([.bangumiProfile], for: .my)
        XCTAssertEqual(app.navPath(for: .my), [.bangumiProfile])
        app.back()
        XCTAssertTrue(app.navPath(for: .my).isEmpty)
        XCTAssertEqual(app.navPath(for: .home), [.bangumiCalendar])
        XCTAssertTrue(app.path.isEmpty)
        var presented = false
        app.pushPresented { presented = true }
        XCTAssertTrue(presented)
        app.popPresented { presented = false }
        XCTAssertFalse(presented)
        XCTAssertFalse(app.routeExiting)
    }

    func testRapidSectionSwitchKeepsEveryStackAndLastSelectionWins() {
        let app = AppModel()
        app.setCompact(true)
        app.setNavPath([.bangumiCalendar], for: .home)
        app.setNavPath([.bangumiProfile], for: .my)
        for section in [AppModel.Section.my, .settings, .search, .home, .my] {
            XCTAssertTrue(app.switchSection(section))
            XCTAssertEqual(app.selectedSection, section)
        }
        XCTAssertEqual(app.navPath(for: .home), [.bangumiCalendar])
        XCTAssertEqual(app.navPath(for: .my), [.bangumiProfile])
        XCTAssertFalse(app.routeExiting)
    }

    func testDetailSourceSurvivesNavigationAndSourceLessRoutesRemainSupported() {
        let app = AppModel()
        app.setCompact(true)
        app.selectedSection = .my
        let source = DetailTransitionSource(section: .my, list: "calendar", instance: UUID(), position: "1")
        app.openBangumiSubject(id: 42, source: source)
        guard case .bangumiSubject(let id, _, let actual) = app.navPath(for: .my).last else {
            return XCTFail("Missing subject route")
        }
        XCTAssertEqual(id, 42)
        XCTAssertEqual(actual, source)
        app.back()
        app.openBangumiSubject(id: 42)
        guard case .bangumiSubject(_, _, let fallback) = app.navPath(for: .my).last else {
            return XCTFail("Missing source-less route")
        }
        XCTAssertNil(fallback)
    }
    #endif

    func testCompactReducedMotionNavigationLandsImmediately() {
        let app = AppModel()
        app.setCompact(true)
        app.reduceMotion = true

        XCTAssertTrue(app.switchSection(.my))
        XCTAssertEqual(app.selectedSection, .my)
        app.openBangumiProfile()
        XCTAssertEqual(app.navPath(for: .my), [.bangumiProfile])
        app.back()
        XCTAssertTrue(app.navPath(for: .my).isEmpty)
        XCTAssertFalse(app.routeExiting)
    }

    #if os(macOS)
    func testSignOutCancelsCompactNavigationDuringFade() async throws {
        let app = AppModel()
        app.setCompact(true)
        app.selectedSection = .my
        app.openBangumiProfile()
        XCTAssertTrue(app.routeExiting)

        app.signOut()
        try await Task.sleep(for: .seconds(Motion.exitSeconds + Motion.restoreDelay + Motion.standardSeconds))
        XCTAssertTrue(app.navPath(for: .my).isEmpty)
        XCTAssertFalse(app.routeExiting)
        XCTAssertEqual(app.selectedSection, .home)
    }

    private func waitForRouteLanding(_ app: AppModel) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while app.routeExiting, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(app.routeExiting, "转场应正常落地并解除退场状态")
    }

    #endif

    func testPresentLocalFileSetsPreparationWithoutTouchingHomeError() {
        let app = AppModel()
        app.phase = .onboarding
        app.home.error = nil

        let url = URL(fileURLWithPath: "/tmp/ocplayer-lifecycle-test.mkv")
        app.presentLocalFile(url)

        XCTAssertEqual(app.phase, .ready)
        XCTAssertNotNil(app.presentedPlayer)
        XCTAssertEqual(app.presentedPlayer?.uri, url.path)
        guard case .loading(let title) = app.playbackPreparation else {
            return XCTFail("local present must show preparation loading")
        }
        XCTAssertEqual(title, url.lastPathComponent)
        XCTAssertNil(app.home.error)
    }

    func testPresentLocalFileRejectsNonFileURLSchemes() {
        let app = AppModel()
        app.phase = .onboarding
        app.home.error = nil

        let customURL = URL(string: "ocplayer://anything/etc/passwd")!
        app.presentLocalFile(customURL)

        XCTAssertEqual(app.phase, .onboarding)
        XCTAssertNil(app.presentedPlayer)
        XCTAssertNil(app.playbackPreparation)
    }

    func testPlayerClosePolicyRejectsStaleDismissAfterNewRequest() {
        let oldID = UUID()
        let newID = UUID()
        XCTAssertTrue(PlayerClosePolicy.shouldDismiss(presentedID: oldID, closingID: oldID))
        XCTAssertFalse(PlayerClosePolicy.shouldDismiss(presentedID: newID, closingID: oldID))
        XCTAssertFalse(PlayerClosePolicy.shouldDismiss(presentedID: nil, closingID: oldID))
        XCTAssertFalse(PlayerClosePolicy.shouldDismiss(presentedID: oldID, closingID: nil))
    }

    func testDismissPlayerClearsPresentedPlayerAndNowPlayingItem() {
        let app = AppModel()
        app.phase = .ready
        let request = PlaybackRequest(title: "ep-1", uri: "/tmp/ep1.mkv")
        app.presentedPlayer = request
        app.nowPlayingItem = MediaItem(id: "ep-1", name: "第1集", kind: .episode)
        app.retryPlaybackItem = app.nowPlayingItem
        app.nextEpisode = nil

        app.dismissPlayer()

        XCTAssertNil(app.presentedPlayer)
        XCTAssertNil(app.nowPlayingItem)
        XCTAssertNil(app.retryPlaybackItem)
        XCTAssertNil(app.nextEpisode)
    }

    func testLibraryPageCursorIsRetainedPerLibrary() {
        let app = AppModel()
        let firstLibrary = MediaLibrary(id: "movies", name: "电影", collectionType: .movies)
        let secondLibrary = MediaLibrary(id: "shows", name: "剧集", collectionType: .tvshows)
        let firstPage = AppModel.LibraryPage(
            items: [MediaItem(id: "movie-1", name: "电影1", kind: .movie)],
            totalCount: 500,
            nextStartIndex: 200,
            lastPageWasFull: true
        )
        let secondPage = AppModel.LibraryPage(
            items: [MediaItem(id: "show-1", name: "剧集1", kind: .series)],
            totalCount: 300,
            nextStartIndex: 100,
            lastPageWasFull: true
        )

        app.cacheLibraryPage(firstPage, for: firstLibrary.id)
        app.cacheLibraryPage(secondPage, for: secondLibrary.id)

        let firstKey = AppModel.LibraryPageKey(libraryID: firstLibrary.id)
        let secondKey = AppModel.LibraryPageKey(libraryID: secondLibrary.id)
        XCTAssertEqual(app.libraryPages[firstKey]?.nextStartIndex, 200)
        XCTAssertEqual(app.libraryPages[secondKey]?.nextStartIndex, 100)

        app.clearLibraryPage(for: firstLibrary.id)

        XCTAssertNil(app.libraryPages[firstKey])
        XCTAssertEqual(app.libraryPages[secondKey]?.nextStartIndex, 100)
    }

    /// 库内搜索曾与浏览页**共用**同一格分页缓存：搜「败犬女主」→ 点进详情 → 回首页
    /// → 再点该库，`LibraryView.searchText`（`@State`）随视图重建已空，缓存里却还是
    /// 那几条搜索结果 → 搜索框空着、网格只剩当初搜出来的几个，且没有任何入口能切回
    /// 浏览页（只能重新搜一次再清空）。键带上搜索词后两者各占一格。
    func testBrowsingPageSurvivesAnInLibrarySearch() {
        let app = AppModel()
        let library = MediaLibrary(id: "shows", name: "剧集", collectionType: .tvshows)
        let browsing = AppModel.LibraryPage(
            items: (1...3).map { MediaItem(id: "show-\($0)", name: "剧集\($0)", kind: .series) },
            totalCount: 300,
            nextStartIndex: 100,
            lastPageWasFull: true
        )
        let searched = AppModel.LibraryPage(
            items: [MediaItem(id: "show-42", name: "败犬女主太多了", kind: .series)],
            totalCount: 1,
            nextStartIndex: 1,
            lastPageWasFull: false
        )

        app.cacheLibraryPage(browsing, for: library.id)
        app.cacheLibraryPage(searched, for: library.id, searchTerm: "败犬女主")

        // 回到该库时取页键是浏览页（空词），网格必须是原来那 3 条、而不是搜索结果。
        let browsingKey = AppModel.LibraryPageKey(libraryID: library.id)
        XCTAssertEqual(app.libraryPages[browsingKey]?.items.count, 3)
        XCTAssertEqual(app.libraryPages[browsingKey]?.nextStartIndex, 100)
        XCTAssertEqual(app.libraryPages[browsingKey]?.totalCount, 300)
        // 同一个库、不同词的格子互不影响。
        XCTAssertEqual(
            app.libraryPages[AppModel.LibraryPageKey(libraryID: library.id, searchTerm: "败犬女主")]?.items.count,
            1
        )
    }

    /// 搜索页之间的连带作废：搜索框一次只装一个词、切库还会清空，旧词的格子再也读不到，
    /// 不能留在字典里无界累积；浏览页是「切走再回来」的落脚点，必须保住。
    func testNewSearchTermDropsStaleSearchPagesButKeepsBrowsing() {
        let app = AppModel()
        let library = MediaLibrary(id: "shows", name: "剧集", collectionType: .tvshows)
        let browsing = AppModel.LibraryPage(items: [], totalCount: 300, nextStartIndex: 100)
        let firstSearch = AppModel.LibraryPage(items: [], totalCount: 1, nextStartIndex: 1)
        let secondSearch = AppModel.LibraryPage(items: [], totalCount: 2, nextStartIndex: 2)

        app.cacheLibraryPage(browsing, for: library.id)
        app.cacheLibraryPage(firstSearch, for: library.id, searchTerm: "败犬")
        app.cacheLibraryPage(secondSearch, for: library.id, searchTerm: "女主")

        XCTAssertNil(app.libraryPages[AppModel.LibraryPageKey(libraryID: library.id, searchTerm: "败犬")])
        XCTAssertEqual(
            app.libraryPages[AppModel.LibraryPageKey(libraryID: library.id, searchTerm: "女主")]?.totalCount,
            2
        )
        XCTAssertEqual(app.libraryPages[AppModel.LibraryPageKey(libraryID: library.id)]?.totalCount, 300)
    }
}
