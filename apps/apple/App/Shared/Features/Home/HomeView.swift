import AppDesignKit
import CoreModel
import MetadataKit
import SwiftUI

/// 首页：按设置「首页栏目」的顺序渲染 继续观看 / 接下来看 / 最近添加 / 媒体库。
/// 关掉的栏目不渲染（设置页仍保留条目，可随时再打开）；全关时显示空态而不是
/// 「服务器没有内容」。
struct HomeView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.contentLeading) private var contentLeading
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    private var isCompact: Bool { sizeClass == .compact }
    private var stillWidth: CGFloat { isCompact ? Metrics.compactStillWidth : Metrics.stillWidth }
    /// 「最近添加」Rail 的卡宽：紧凑 165 / 常规 230。**定宽必须显式给**——
    /// `MediaArtwork` 的 nil 语义是「跟随网格列宽」，横排 Rail 里没有列宽可跟随。
    /// 这一栏是 **16:9 横版**（`LatestCard`），不是海报，理由见那个类型。
    private var latestWidth: CGFloat { isCompact ? Metrics.compactLatestWidth : Metrics.latestWidth }

    /// 首页栏目顺序与显隐（设置页「首页栏目」可调）。布局里含**已关闭**的栏目，
    /// 首页只渲染 `visible`——关掉的栏目仍在设置页保留，随时可以再打开。
    @AppStorage(SettingsKeys.homeSections) private var homeSectionsRaw = HomeSectionPreference.defaultRaw
    private var homeLayout: HomeSectionLayout { HomeSectionPreference.decode(homeSectionsRaw) }
    private var homeSections: [HomeSection] { homeLayout.visible }

    /// macOS 导航栏搜索框的词（顶栏药丸右侧）；iOS 没有这一层——搜索入口是
    /// 底部的放大镜 Tab（见 `HomeSearchView`），这里恒为空、分支不生效。
    @State private var searchText = ""
    @State private var searchSource = UnifiedSearchSource.defaultSource
    @State private var renamingLibrary: MediaLibrary?
    @State private var renameLibraryInput = ""
    @State private var deletingLibrary: MediaLibrary?
    @State private var matchingFileTarget: FileLibraryMatchTarget?
    @State private var fileLibraryActionError: String?

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Group {
            if isSearching {
                UnifiedSearchContent(query: $searchText, source: searchSource)
            } else if !app.hasActiveMediaSource {
                noServerState
            } else if homeSections.isEmpty {
                // 栏目全关：不铺骨架、也不说「服务器没有内容」——那两样都会把
                // 用户的主动选择说成故障。栏目都还在设置页，一键就能回去开。
                allSectionsClosedState
            } else {
                // 三态判定收在 `AppModel.homePresentation`（可测）：
                // **只要手上有内容就显示内容**，加载中 / 部分失败都不回退骨架屏——
                // 判据是三条 rail 的并集，不是单看 `latest`（服务器可以没有
                // 「最近添加」，那样会在有缓存时还一直转骨架，实测过）。
                switch app.homePresentation {
                case .loading:
                    loadingState
                case .error(let message):
                    errorState(message)
                case .content:
                    content
                }
            }
        }
        .motion(Motion.slide, value: isSearching)
        // 骨架 / 失败 / 空态 / 内容四态同拍交叉淡变（与 LibraryView 的
        // `.motion(..., value: isLoading)` 同构）；否则首载慢于启动动画时，
        // 骨架撤下会直接硬切到成品页。
        .motion(Motion.standard, value: app.homePresentation)
        .activeMacNavigationTitle("首页")
        .alert(
            "重命名分类",
            isPresented: Binding(
                get: { renamingLibrary != nil },
                set: { if !$0 { renamingLibrary = nil } }
            ),
            presenting: renamingLibrary
        ) { target in
            TextField("分类名称", text: $renameLibraryInput)
            Button("取消", role: .cancel) { renamingLibrary = nil }
            Button("保存") {
                let newName = renameLibraryInput.trimmingCharacters(in: .whitespacesAndNewlines)
                renamingLibrary = nil
                guard !newName.isEmpty, let sourceID = app.activeFileSourceID else { return }
                Task {
                    do {
                        _ = try await app.fileLibrary.renameLibrary(sourceID: sourceID, libraryID: target.id, name: newName)
                    } catch {
                        fileLibraryActionError = error.localizedDescription
                    }
                }
            }
        } message: { target in
            Text("为「\(target.name)」设置新的显示名称。")
        }
        .alert(
            "删除分类？",
            isPresented: Binding(
                get: { deletingLibrary != nil },
                set: { if !$0 { deletingLibrary = nil } }
            ),
            presenting: deletingLibrary
        ) { target in
            Button("取消", role: .cancel) { deletingLibrary = nil }
            Button("删除分类", role: .destructive) {
                deletingLibrary = nil
                guard let sourceID = app.activeFileSourceID else { return }
                Task {
                    do {
                        try await app.fileLibrary.deleteLibrary(sourceID: sourceID, libraryID: target.id)
                    } catch {
                        fileLibraryActionError = error.localizedDescription
                    }
                }
            }
        } message: { target in
            Text("将从媒体库移除「\(target.name)」及其索引和观看记录，不会删除你的视频文件。")
        }
        .alert(
            "操作失败",
            isPresented: Binding(
                get: { fileLibraryActionError != nil },
                set: { if !$0 { fileLibraryActionError = nil } }
            )
        ) {
            Button("好", role: .cancel) { fileLibraryActionError = nil }
        } message: {
            Text(fileLibraryActionError ?? "")
        }
        .sheet(item: $matchingFileTarget) { target in
            FileLibraryDetailMatchHost(sourceID: target.sourceID, itemID: target.itemID)
        }
        #if os(macOS)
        .activeMacNavigationSubtitle(app.hasActiveMediaSource ? app.activeSourceLabel : "未连接")
        // 常规布局的搜索入口：窗口工具栏搜索框。iOS 走底部放大镜 Tab。
        .unifiedSearchField(query: $searchText, source: $searchSource)
        #else
        // iPhone / iPad：**整块标题去掉**。「首页」已经写在底部 Tab 上，顶部再挂一遍
        // 只白占约 52pt（大标题）——对照 Rex 的首页：第一个栏位标题紧贴状态栏下方，
        // 我们的在 194pt 处（截图像素实测）。去掉标题后剩下的导航栏只承载右上角
        // 那两个按钮（打开 / 刷新），与 Rex 的顶栏形态一致。
        // 搜索入口是放大镜 Tab，不经导航栏，因此不受影响。
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        #endif
        .activeMacToolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                openMediaMenu
                refreshToolbarButton
            }
        }
        .task {
            await app.refreshHomeIfStale()
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            Task { await app.refreshHomeIfStale() }
        }
    }

    /// 「打开」菜单：本地视频文件 / 直连链接。播放入口从设置页迁来（设置只放
    /// 设置），置位 AppModel 的请求标志——fileImporter / URLEntrySheet 挂在
    /// RootView，macOS 文件菜单 Cmd+O / Cmd+Shift+O 走同一对标志。
    private var openMediaMenu: some View {
        Menu {
            Button {
                app.isMediaSourcesPresented = true
            } label: {
                Label("切换媒体来源…", systemImage: "externaldrive")
            }
            if let sourceID = app.activeFileSourceID {
                Button {
                    app.openFileLibraryManagement()
                } label: {
                    Label("管理文件媒体库…", systemImage: "slider.horizontal.3")
                }
                Button {
                    app.addFileLibraryDraft = FileLibraryDraft(sourceID: sourceID)
                } label: {
                    Label("添加分类目录…", systemImage: "folder.badge.plus")
                }
            }
            Divider()
            Button {
                app.isLocalFileImporterPresented = true
            } label: {
                Label("本地视频文件…", systemImage: "folder")
            }
            Button {
                app.isDirectLinkSheetPresented = true
            } label: {
                Label("直连链接…", systemImage: "link")
            }
        } label: {
            Label("打开", systemImage: "folder.badge.plus")
        }
        .accessibilityLabel("打开媒体")
    }

    /// 右上角刷新按钮：点击等同下拉刷新，重新向服务器请求首页与媒体库数据。
    /// 不额外套材质——macOS 26 / iOS 26 的工具栏按钮由系统渲染成液态玻璃，
    /// 手动再叠 `.glassEffect` 会双倍玻璃。加载中换成小转圈给反馈。
    private var refreshToolbarButton: some View {
        Button {
            Task { await app.reloadBrowserData() }
        } label: {
            if app.home.isLoading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "arrow.clockwise")
            }
        }
        .help("刷新首页")
        .accessibilityLabel("刷新首页")
        .disabled(!app.hasActiveMediaSource)
    }

    private var noServerState: some View {
        EmptyState(
            empty: "还没连接服务器",
            systemImage: "antenna.radiowaves.left.and.right.slash",
            message: "连上媒体库后，这里会有继续观看和最近添加。本地文件播放不受影响。",
            actionTitle: "去连接"
        ) {
            app.reconnectFlow()
        }
    }

    /// 所有栏目都被关掉（与服务器有没有内容无关，是用户自己的选择）。
    /// 载体理由同 `errorState`：裸 `EmptyState` 会让氛围背景塌成小块。
    /// 「去设置」走分区切换而非直接 push 子页：常规布局下 `switchSection` 会
    /// 清空导航栈，先 push 的子页会被这次的清栈带掉（见 `selectedSection` 的
    /// didSet），落地只剩（settings），再由 hub 的「首页栏目」行进子页。
    private var allSectionsClosedState: some View {
        PageFillingState {
            EmptyState(
                empty: "首页栏目都已关闭",
                systemImage: "square.grid.2x2",
                message: "栏目还在「设置 → 首页栏目」里，打开开关就会回到首页原来的位置。",
                actionTitle: "去设置",
                action: { app.switchSection(.settings) }
            )
        }
    }

    private var content: some View {
        // 不再包一层 GeometryReader：它会在每次侧栏拖动/窗口变化时强迫整页重测，
        // 滚轮滚动时也更容易和嵌套横向 Rail 抢布局，手感发沉。
        // 宽度由 Rail 内 `.frame(maxWidth: .infinity)` + 卡片固定宽约束。
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // 内容来自缓存（这次刷新没成功）时先摆一行轻提示，再是 rails。
                // 与详情页同一组件、同一套措辞（见 `StaleContentNotice`）。
                if let notice = app.homeStaleNotice {
                    StaleContentBanner(notice: notice)
                        .padding(.horizontal, contentLeading)
                        .padding(.top, 12)
                }
                if let sourceID = app.activeFileSourceID {
                    FileLibraryStatusBanner(sourceID: sourceID)
                        .padding(.horizontal, contentLeading)
                        .padding(.top, 12)
                }
                ForEach(homeSections) { section in
                    sectionRail(section)
                }

                if allConfiguredSectionsEmpty {
                    if let sourceID = app.activeFileSourceID, app.libraries.isEmpty {
                        EmptyState(
                            empty: "还没有分类目录",
                            systemImage: "folder.badge.plus",
                            message: "添加电影或电视剧目录后，扫描与刮削的结果会自动呈现在首页。",
                            actionTitle: "添加分类目录"
                        ) {
                            app.addFileLibraryDraft = FileLibraryDraft(sourceID: sourceID)
                        }
                        .frame(maxWidth: .infinity, minHeight: 280)
                        .padding(.top, 40)
                        .transition(.section)
                    } else {
                        EmptyState(
                            empty: "媒体库暂无可展示内容",
                            systemImage: "sparkles",
                            message: app.isFileLibraryActive
                                ? "目录可能仍在扫描中，或在右上角菜单中检查扫描与刮削任务。"
                                : "服务器上还没有可展示的内容，媒体库可能正在建立索引。"
                        )
                        .frame(maxWidth: .infinity, minHeight: 280)
                        .padding(.top, 40)
                        .transition(.section)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .contentMargins(.horizontal, 0, for: .scrollContent)
        .refreshable { await app.reloadBrowserData() }
        // 下拉刷新会先清空再填充各 Rail 的数组，count 变化触发整体 crossfade。
        .motion(Motion.slide, value: app.home.resume.count)
        .motion(Motion.slide, value: app.home.nextUp.count)
        .motion(Motion.slide, value: app.home.latest.count)
        .motion(Motion.slide, value: app.libraries.count)
    }

    /// 启用的栏目里是否一条内容都没有（空态的判定只看启用栏目）。
    private var allConfiguredSectionsEmpty: Bool {
        homeSections.allSatisfy { section in
            switch section {
            case .resume: app.home.resume.isEmpty
            case .nextUp: app.home.nextUp.isEmpty
            case .latest: app.home.latest.isEmpty
            case .libraries: app.libraries.isEmpty
            }
        }
    }

    @ViewBuilder
    private func sectionRail(_ section: HomeSection) -> some View {
        switch section {
        case .resume:
            if !app.home.resume.isEmpty {
                Rail("继续观看", kind: .still, items: app.home.resume) { item in
                    DetailTransitionCard(list: "home.resume", position: String(item.id), action: { source in app.openSeriesDetail(for: item, source: source) }) { open in
                        StillCard(
                            item: item,
                            server: app.server,
                            actionIcon: "chevron.right",
                            actionAccessibilityLabel: "打开 \(item.seriesName ?? item.name) 详情",
                            width: stillWidth
                        ) {
                            open()
                        }
                    }
                }
                .transition(.section)
            }
        case .nextUp:
            if !app.home.nextUp.isEmpty {
                Rail("接下来看", kind: .still, items: app.home.nextUp) { item in
                    DetailTransitionCard(list: "home.nextUp", position: String(item.id), action: { source in app.openSeriesDetail(for: item, source: source) }) { open in
                        StillCard(
                            item: item,
                            server: app.server,
                            actionIcon: "chevron.right",
                            actionAccessibilityLabel: "打开 \(item.seriesName ?? item.name) 详情",
                            width: stillWidth
                        ) {
                            open()
                        }
                    }
                }
                .transition(.section)
            }
        case .latest:
            if !app.home.latest.isEmpty {
                Rail("最近添加", kind: .latest, items: app.home.latest) { item in
                    DetailTransitionCard(list: "home.latest", position: String(item.id), action: { source in app.openDetail(item, source: source) }) { open in
                        LatestCard(item: item, server: app.server, width: latestWidth) {
                            open()
                        }
                    }
                    .contextMenu {
                        if app.isFileLibraryActive,
                           (item.kind == .movie || item.kind == .series),
                           app.tmdb.isConfigured,
                           app.fileLibrary.capabilities?.tmdbScraping == true {
                            Button {
                                if let sourceID = app.activeFileSourceID {
                                    matchingFileTarget = FileLibraryMatchTarget(sourceID: sourceID, itemID: item.id)
                                }
                            } label: {
                                Label(item.tmdbID == nil ? "手动匹配 TMDB…" : "重新匹配 TMDB…", systemImage: "magnifyingglass")
                            }
                        }
                    }
                }
                .transition(.section)
            }
        case .libraries:
            if !app.libraries.isEmpty {
                Rail("媒体库", kind: .still, items: app.libraries) { library in
                    LibraryCard(
                        library: library,
                        server: app.server,
                        // 服务端没给库封面的库（合集库是必然）：用库里内容的海报拼一张。
                        collageURLs: app.libraryCoverURLs(for: library),
                        width: stillWidth
                    ) {
                        app.openLibrary(library)
                    }
                    .contextMenu {
                        if let sourceID = app.activeFileSourceID {
                            Button {
                                renameLibraryInput = library.name
                                renamingLibrary = library
                            } label: {
                                Label("重命名分类…", systemImage: "pencil")
                            }
                            Button {
                                app.addFileLibraryDraft = FileLibraryDraft(sourceID: sourceID, targetLibraryID: library.id)
                            } label: {
                                Label("追加文件夹到此分类…", systemImage: "folder.badge.plus")
                            }
                            Button {
                                Task { try? await app.fileLibrary.scan(sourceID: sourceID, libraryID: library.id) }
                            } label: {
                                Label("扫描此分类", systemImage: "arrow.triangle.2.circlepath")
                            }
                            Divider()
                            Button {
                                app.openFileLibraryManagement()
                            } label: {
                                Label("管理分类与文件夹…", systemImage: "slider.horizontal.3")
                            }
                            Button(role: .destructive) {
                                deletingLibrary = library
                            } label: {
                                Label("删除分类…", systemImage: "trash")
                            }
                        }
                    }
                    // 卡片进入可视区、会话或元数据更新时解析随机海报封面（有界、凑齐 4 张后稳定不闪）。
                    .task(id: "\(app.sessionGeneration)-\(library.id)-\(library.primaryImageTag ?? "")-\(app.fileLibrary.metadataRevision)-\(app.libraryCoverURLs(for: library).count)") {
                        await app.resolveLibraryCoverIfNeeded(for: library)
                    }
                }
                .transition(.section)
            } else if let error = app.librariesError {
                // 顶栏「媒体库」按钮撤掉后，常规布局下库列表加载失败的唯一出口。
                // 版式对齐 Rail（标题 + 14pt 间距 + 内容行），只是内容换成错误行。
                VStack(alignment: .leading, spacing: 14) {
                    Text("媒体库")
                        .font(.title3.weight(.bold))
                        .padding(.horizontal, contentLeading)
                    HStack {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Button(UIStrings.retry) {
                            Task { await app.reloadBrowserData() }
                        }
                        .controlSize(.small)
                    }
                    .padding(.horizontal, contentLeading)
                }
                .padding(.top, 24)
                .transition(.section)
            }
        }
    }

    private var loadingState: some View {
        // 骨架屏：按设置里启用的栏目铺和真实布局同结构的 Rail（继续观看 /
        // 接下来看 = 剧照卡，最近添加 = 16:9 横版卡，媒体库 = 剧照卡），数据加载完
        // 原位替换。
        //
        // 内容型栏目铺几条按上一次成功加载的结论走（`home.railPresence`，跨启动
        // 保留）——写死的话，没有「继续观看」的服务器上骨架撤掉时会塌掉几百 pt。
        // 媒体库栏是导航入口，不占 presence 位：可达的服务器几乎必有可见库。
        let presence = app.home.railPresence
        // 上一次内容栏目全空（空库 / 全新服务器）：还是铺「最近添加」，全空的
        // 加载页看着像卡死。
        let showsLatest = presence.latest || presence.railCount == 0
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(homeSections) { section in
                    switch section {
                    case .resume:
                        if presence.resume {
                            SkeletonRail(title: "继续观看", kind: .still)
                        }
                    case .nextUp:
                        if presence.nextUp {
                            SkeletonRail(title: "接下来看", kind: .still)
                        }
                    case .latest:
                        if showsLatest {
                            SkeletonRail(title: "最近添加", kind: .latest)
                        }
                    case .libraries:
                        SkeletonRail(title: "媒体库", kind: .still)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 12)
        }
        .scrollDisabled(true)
        .skeletonShimmer()
    }

    private func errorState(_ message: String) -> some View {
        // 载体理由见 `PageFillingState`：裸 EmptyState 会让氛围背景塌成小块、
        // 顶栏变纯白（实测像素 (249,249,249)）。
        PageFillingState {
            EmptyState(failure: message, title: "首页加载失败", systemImage: "wifi.exclamationmark") {
                Task { await app.reloadBrowserData() }
            }
        }
    }
}
// MARK: - 全库搜索（搜索 Tab / 导航栏搜索框，两端共用）

/// iOS 放大镜 Tab（`Tab(role: .search)`）的落点页：只管入口形态（常驻搜索框 +
/// 未输入时的提示），结果与分页交给共用的 `HomeSearchContent`。搜索原先挂在
/// 首页 `.searchable` 上——iOS 26/27 实测「minimize 搜索 + 导航栏存在工具栏项」
/// 时点 X 收起会被系统重新展开（导航栏搜索的宿主互扰，与按钮分合无关），
/// 挪到搜索 Tab 彻底脱离导航栏。
struct HomeSearchView: View {
    @State private var searchText = ""
    @State private var searchSource = UnifiedSearchSource.defaultSource

    var body: some View {
        Group {
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                PageFillingState {
                    EmptyState(
                        empty: searchSource.title,
                        systemImage: "magnifyingglass",
                        message: "选择媒体库、Bangumi 或 MoviePilot；直接搜索默认检索媒体库。"
                    )
                }
            } else {
                UnifiedSearchContent(query: $searchText, source: searchSource)
            }
        }
        .navigationTitle("搜索")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .unifiedSearchField(query: $searchText, source: $searchSource)
    }
}

/// 搜索结果区（iOS 搜索 Tab 与 macOS 首页导航栏搜索框共用）：词由调用方经
/// `query` 传入，加载 / 分页 / 作废逻辑都住在这里。防抖与「词变了作废在途
/// 请求」由 `.task(id: query)` 承担——比手写 debounce Task 少一层状态。
struct HomeSearchContent: View {
    @Binding var query: String
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.contentLeading) private var contentLeading
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    private var isCompact: Bool { sizeClass == .compact }

    /// 结果是瞬态数据，只住本视图 `@State`，不进 AppModel 的分页缓存——离开
    /// 搜索就该回到初始态，库页「切回来不重拉」的缓存语义对搜索不成立。
    @State private var searchResults: [MediaItem] = []
    @State private var searchTotalCount: Int?
    @State private var searchNextStartIndex = 0
    @State private var searchLastPageWasFull = false
    @State private var isSearchLoading = false
    @State private var isSearchLoadingMore = false
    @State private var searchError: String?
    /// 本词的搜索结论是否已落地（出结果 / 为空 / 失败都算）。落地前 `searchContent`
    /// 显示骨架屏——打字瞬间就为真，直接渲染空态会先闪一帧错误的「没有匹配」。
    /// 注意它**只**用来区分「还在搜」和「搜完了」，不能拿它把整个搜索态挡回
    /// 初始态：那样有旧结果时每改一个字都会整页弹回再跳回来。
    @State private var searchLanded = false
    /// 在途的旧搜索请求靠它落账前自行作废，不写回过期页。
    @State private var activeSearchID: UUID?
    private static let searchPageSize = 100

    /// 搜索区当前展示的根级状态。用来只在该状态真正切换时驱动一次过渡，
    /// 避免旧结果换新结果时整页跟着动画。
    private enum SearchPhase: Equatable {
        case loading
        case failure(String)
        case empty
        case results
    }

    private var searchPhase: SearchPhase {
        if searchResults.isEmpty && (isSearchLoading || !searchLanded) { return .loading }
        if let searchError, searchResults.isEmpty { return .failure(searchError) }
        if searchResults.isEmpty { return .empty }
        return .results
    }

    var body: some View {
        searchContent
            .task(id: "\(app.sessionGeneration)#\(query)") { await queryChanged() }
    }

    /// 词变了：作废旧请求的落账资格（防抖 cancel 管不到已经 await 出去的
    /// URLSession 请求——置 nil 后旧词翻页回来会在自己的 `activeSearchID ==
    /// loadID` 守卫处自行作废，不会追加进新词结果、也不会覆盖翻页游标），
    /// 清旧结论，防抖 350ms 后重取。**不**把 body 挡回初始态：手上还有旧结果
    /// 就继续显示旧结果，没有旧结果才进骨架屏（见 `searchLanded`）。
    private func queryChanged() async {
        activeSearchID = nil
        isSearchLoading = false
        isSearchLoadingMore = false
        searchLanded = false
        // 旧词的失败文案不能留到新词：`searchError` 只在 `runSearch` 里重置，
        // 那是防抖之后——不清的话这段窗口里 footer 会一边显示新结果、一边挂着
        // 旧词的报错。
        searchError = nil
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // 输入清空：退出结果态，作废旧结果防下次进入闪旧数据。
            searchResults = []
            searchTotalCount = nil
            searchNextStartIndex = 0
            searchLastPageWasFull = false
            return
        }
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        await runSearch(reset: true)
    }

    private var hasMoreSearchResults: Bool {
        if let searchTotalCount { return searchNextStartIndex < searchTotalCount }
        return searchLastPageWasFull
    }

    /// 列宽与库页海报墙同款（`PosterGrid`）：紧凑端 3 列、卡宽跟随列宽，
    /// 搜索结果和库浏览观感一致。
    private var searchColumns: [GridItem] {
        PosterGrid.columns(compact: isCompact)
    }

    private var searchCardWidth: CGFloat? { PosterGrid.cardWidth(compact: isCompact) }


    private var searchContent: some View {
        Group {
            // 骨架屏：本词结论还没落地（含 350ms 防抖窗口）或正在重取，且手上
            // 没有旧结果可留。有旧结果时不进这一支——旧结果原地留着，新结果
            // 回来直接替换，改词就不会闪。
            if searchResults.isEmpty && (isSearchLoading || !searchLanded) {
                ScrollView {
                    LazyVGrid(columns: searchColumns, alignment: .leading, spacing: PosterGrid.rowSpacing(compact: isCompact)) {
                        ForEach(0..<24, id: \.self) { _ in
                            SkeletonPosterCard(width: searchCardWidth)
                        }
                    }
                    .padding(.horizontal, contentLeading)
                    .padding(.vertical, 28)
                }
                .scrollDisabled(true)
                .skeletonShimmer()
            } else if let searchError, searchResults.isEmpty {
                PageFillingState {
                    EmptyState(failure: searchError, systemImage: "wifi.exclamationmark") {
                        Task { await runSearch(reset: true) }
                    }
                }
            } else if searchResults.isEmpty {
                // 服务端 searchTerm 对单字不匹配（Jellyfin/Emby 的分词行为，
                // 实测两字以上的子串才命中），单字无结果时给引导而不是让它
                // 看起来像坏了。
                let term = query.trimmingCharacters(in: .whitespaces)
                PageFillingState {
                    EmptyState(
                        empty: term.count < 2
                            ? "「\(term)」没有匹配"
                            : "没有匹配「\(term)」的结果",
                        systemImage: "magnifyingglass",
                        // 粒度说清楚：检索的是电影 / 剧集条目本身，单集标题搜不到
                        // （分集搜索是刻意不做的，见 CHANGELOG）。
                        message: term.count < 2
                            ? "搜索至少要两个字，多输入几个字试试。"
                            : "只匹配电影与剧集条目，单集标题不参与检索。"
                    )
                }
            } else {
                ScrollView {
                    // footer 必须待在 lazy 容器里：`onAppear` 在非 lazy 的
                    // ScrollView 内容里只在加入视图树时触发一次，那样第 3 页
                    // 起就不会再自动预取，只能手点。
                    LazyVStack(spacing: 0) {
                        LazyVGrid(columns: searchColumns, alignment: .leading, spacing: PosterGrid.rowSpacing(compact: isCompact)) {
                            ForEach(searchResults) { item in
                                DetailTransitionCard(list: "home.search", position: String(item.id), action: { source in app.openDetail(item, source: source) }) { open in
                                    PosterCard(item: item, server: app.server, width: searchCardWidth) {
                                        open()
                                    }
                                }
                                .transition(reduceMotion ? .identity : .section)
                            }
                        }
                        .padding(.horizontal, contentLeading)
                        .padding(.vertical, 28)

                        if hasMoreSearchResults || isSearchLoadingMore {
                            searchLoadMoreFooter
                                .padding(.bottom, 28)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .motion(Motion.standard, value: searchResults.count)
            }
        }
        .motion(Motion.standard, value: searchPhase)
    }

    private var searchLoadMoreFooter: some View {
        VStack(spacing: 10) {
            if let searchError, !searchResults.isEmpty {
                Text(searchError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if isSearchLoadingMore {
                ProgressView()
                    .controlSize(.regular)
            } else {
                Button(UIStrings.loadMore) {
                    Task { await runSearch(reset: false) }
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        // footer 进入可视区即预取下一页，不用手动点。前提是它待在 lazy 容器里
        // （见 searchContent 的 LazyVStack），否则只在加入视图树时触发一次。
        .onAppear {
            guard hasMoreSearchResults, !isSearchLoading, !isSearchLoadingMore else { return }
            Task { await runSearch(reset: false) }
        }
    }

    /// 全库搜索一页（电影 + 剧集，与首页卡片粒度一致）。
    private func runSearch(reset: Bool) async {
        guard app.hasActiveMediaSource else { return }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        // 会话代次：搜索在途时切了来源，旧来源的结果不能落进新会话。
        let generation = app.sessionGeneration

        let loadID = UUID()
        activeSearchID = loadID
        if reset {
            isSearchLoading = true
        } else {
            isSearchLoadingMore = true
        }
        searchError = nil
        defer {
            if activeSearchID == loadID {
                isSearchLoading = false
                isSearchLoadingMore = false
            }
        }

        do {
            if let sourceID = app.activeFileSourceID {
                let startIndex = reset ? 0 : searchNextStartIndex
                let page = try await app.loadFileLibraryPage(
                    sourceID: sourceID,
                    libraryID: nil,
                    searchTerm: term,
                    sort: nil,
                    watchState: nil,
                    startIndex: startIndex,
                    limit: Self.searchPageSize
                )
                guard !Task.isCancelled, activeSearchID == loadID else { return }
                guard app.fileLibrarySessionIsCurrent(generation, sourceID: sourceID) else {
                    query = ""
                    return
                }
                if reset {
                    searchResults = page.items
                } else {
                    var seen = Set(searchResults.map(\.id))
                    searchResults.append(contentsOf: page.items.filter { seen.insert($0.id).inserted })
                }
                searchTotalCount = page.totalRecordCount
                searchNextStartIndex = startIndex + page.items.count
                searchLastPageWasFull = page.items.count >= Self.searchPageSize
                searchLanded = true
                return
            }

            guard let server = app.server else { return }
            let descriptor = MediaPageDescriptor(
                parentID: nil, kinds: [.movie, .series], recursive: true,
                sort: nil, watchState: nil, searchTerm: term)
            guard let page = try await app.metadata.refreshPage(
                descriptor, startIndex: reset ? 0 : searchNextStartIndex,
                limit: Self.searchPageSize) else { return }
            guard !Task.isCancelled, activeSearchID == loadID else { return }
            // 会话已换（搜索在途时切了服务器）：本词结果作废。清空搜索词回到
            // rails——留着词的话 searchLanded 永远是 false，会一直卡在骨架屏。
            guard app.sessionIsCurrent(generation, server: server) else {
                query = ""
                return
            }
            // 仓储返回的是该查询的累计页（已按 id 去重），视图不再维护第二份分页。
            searchResults = page.value.items
            searchTotalCount = page.value.totalCount
            searchNextStartIndex = page.value.nextStartIndex
            searchLastPageWasFull = page.value.lastPageWasFull
            searchLanded = true
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, activeSearchID == loadID else { return }
            // `localizedDescription` 而不是 `"\(error)"`：JellyfinError 是
            // LocalizedError 不是 CustomStringConvertible，插值会把
            // `JellyfinError(kind: …)` 这种反射串直接摆给用户。
            searchError = error.localizedDescription
            searchLanded = true
        }
    }
}
