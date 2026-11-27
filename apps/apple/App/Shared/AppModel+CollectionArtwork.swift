import CoreModel
import DiagnosticsKit
import Foundation
import JellyfinKit
import MetadataKit

/// 合集（Jellyfin / Emby 的 Collection / BoxSet）与**媒体库卡**的封面。
///
/// ## 为什么需要这一层
///
/// 合集与合集库在服务端**一张图都没有**：实测 `ImageTags` / `BackdropImageTags` 都是空，
/// 7 种图片类型（Primary / Backdrop / Thumb / Logo / Art / Banner / Disc）**全部 404**。
/// 官方 web 端对此的兜底是一个 Material 图标（`video_library`），也就是一块灰底 ——
/// 但用户的信息诉求是「这里该有几张电影海报」。
///
/// 两条互补的路：
/// 1. **合集条目**：借 TMDB 合集的海报（`refreshTMDbCollection` 定位）。
/// 2. **合集库本身**（首页「媒体库」那一排的库卡）：服务端与 TMDB 都没有「一个库」的封面，
///    所以用**库里内容的海报拼一张** —— 列合集 → 取成员电影的海报 → 2×2 拼图。
///    只依赖服务端，**不需要 TMDB key**。
///
/// 两条路都按条目 / 库 id 做会话级缓存，并在换会话时清空（id 只在那台服务器上有意义）。
extension AppModel {

    /// 网格卡上该用的 TMDB 合集海报 URL。nil = 还没解析出来 / TMDB 上没有这个合集。
    ///
    /// **只补缺**：条目自己有服务端图（`primaryImageTag`）时返回 nil，照旧用服务端的图——
    /// 与详情页「TMDB 只补服务端缺的」同一条策略。合集的常态是服务端没图，所以这里
    /// 基本都会走到 TMDB 那条。
    func collectionPosterURL(for item: MediaItem, width: Int) -> URL? {
        guard item.kind == .boxSet, item.primaryImageTag == nil else { return nil }
        guard let path = collectionArtwork[item.id] else { return nil }
        // TMDB 的图**免鉴权**（CDN 不校验），调用方传 nil authHeader。
        return TMDbImageSize.url(path: path, requestedWidth: width)
    }

    /// 记下某合集的 TMDB 海报路径（详情页读到 overlay 后同步给网格，省掉一次解析）。
    func noteCollectionArtwork(itemID: MediaItem.ID, posterPath: String?) {
        guard let posterPath, !posterPath.isEmpty else { return }
        collectionArtwork[itemID] = posterPath
    }

    /// 「进入可视区解析一次」的统一机具：in-flight 去重、并发上限、attempted 记账
    /// （**只有确定结论才记账**——断网/401/429 不记，记了的话一次网络抖动就让这些
    /// 卡片此后永远空白，只能重启 App）、取消静默、失败告警。
    /// 合集封面与库卡封面两份机具曾逐字段复制（存储声明在 `AppModel.swift`）。
    ///
    /// - Parameter body: 解析体；返回「是否为确定结论」（成功 / 命中缓存 / 确认没有
    ///   都算；会话过期返回 false 不记账，新会话可重试）。
    private func resolveArtworkOnce<ID: Hashable>(
        id: ID,
        label: String,
        isResolved: () -> Bool,
        attempted: ReferenceWritableKeyPath<AppModel, Set<ID>>,
        inFlight: ReferenceWritableKeyPath<AppModel, Set<ID>>,
        concurrency: Int,
        body: () async throws -> Bool
    ) async {
        guard !isResolved(),
              !self[keyPath: attempted].contains(id),
              !self[keyPath: inFlight].contains(id),
              self[keyPath: inFlight].count < concurrency
        else { return }
        self[keyPath: inFlight].insert(id)
        defer { self[keyPath: inFlight].remove(id) }
        do {
            if try await body() {
                self[keyPath: attempted].insert(id)
            }
        } catch where CancellationClassifier.isCancellation(error) {
            // 取消时不该记账、更不该记 warning。
            return
        } catch {
            // 连列表都拉不到（离线 / 服务端出错）：不记账，下次进入可视区再试。
            AppDiagnostics.logWarning(label, fields: ["error": .string("\(error)")])
        }
    }

    /// 卡片进入可视区时解析一次该合集的海报。**有界、失败不重试**。
    ///
    /// 成本：一次成员列表（走缓存装饰器、会写库）+ 最多 `collectionMemberLookupLimit`
    /// 次电影详情 + 一次合集详情；命中缓存时**一个请求都不发**（见
    /// `TMDbEnricher.refreshCollection` 的早退）。之所以按「卡片出现」触发而不是
    /// 进库时全量跑：可见即需要，滚动扫过几十个合集也不会一次打上百个请求。
    func resolveCollectionArtworkIfNeeded(for item: MediaItem) async {
        guard item.kind == .boxSet, item.primaryImageTag == nil else { return }
        guard tmdb.isReady, let server, let tenant = currentTenant else { return }
        let generation = sessionGeneration
        await resolveArtworkOnce(
            id: item.id,
            label: "合集封面解析失败 item=\(item.name)",
            isResolved: { self.collectionArtwork[item.id] != nil },
            attempted: \.collectionArtworkAttempted,
            inFlight: \.collectionArtworkInFlight,
            concurrency: Self.collectionArtworkConcurrency
        ) {
            // 成员：仓储优先读已恢复的页，缺失才请求；查询形态仍由仓储唯一一份收口。
            let page: MediaPageContent
            if let cached = await metadata.cachedCollectionMembers(itemID: item.id) {
                page = cached.value
            } else if let refreshed = try await metadata.refreshCollectionMembers(itemID: item.id) {
                page = refreshed.value
            } else {
                return false
            }
            guard sessionIsCurrent(generation, server: server) else { return false }
            let outcome = await tmdb.refreshCollection(item: item, members: page.items,
                                                       tenant: tenant)
            guard sessionIsCurrent(generation, server: server) else { return false }
            let overlay = await tmdb.overlay(for: item, tenant: tenant)
            guard sessionIsCurrent(generation, server: server) else { return false }
            noteCollectionArtwork(itemID: item.id, posterPath: overlay?.posterPath)
            // **只有确定结论才记账**：成功、命中缓存、「TMDB 上确实没有这个合集」都算；
            // `.failed`（断网 / 401 / 429）不算。这条区分依赖 `RefreshOutcome`
            // （早先它返回 Bool，两种结局都是 false，必然踩坑）。
            return outcome.isConclusive
        }
    }

    // MARK: - 媒体库卡封面（首页「媒体库」那排）

    /// 库卡上该用的封面图（最多 4 张，按 2×2 拼）。空 = 还没解析出来 / 拼不出来。
    ///
    /// **只补缺**：库自己有服务端封面（`primaryImageTag`）时返回空，照旧用服务端那张。
    func libraryCoverURLs(for library: MediaLibrary) -> [URL] {
        libraryCoverArt[library.id] ?? []
    }

    /// 首页媒体库列表到位后，统一为没有独立封面的库补齐 2×2 随机海报拼图（本地文件库与媒体服务器共用）。
    func resolveMissingLibraryCovers(for libraries: [MediaLibrary], generation: Int) async {
        guard sessionGeneration == generation else { return }
        let validIDs = Set(libraries.map(\.id))
        libraryCoverArt = libraryCoverArt.filter { validIDs.contains($0.key) }
        libraryCoverAttempted = libraryCoverAttempted.filter {
            validIDs.contains($0) && (libraryCoverArt[$0]?.count ?? 0) >= Self.libraryCoverCount
        }
        for lib in libraries where lib.primaryImageTag == nil && (libraryCoverArt[lib.id]?.count ?? 0) < Self.libraryCoverCount {
            guard sessionGeneration == generation else { return }
            await resolveLibraryCoverIfNeeded(for: lib)
        }
    }

    /// 卡片进入可视区时解析一次该库的封面。**有界、失败不重试**（与合集卡同一套规矩）。
    ///
    /// 服务端对合集库一张图都不给（7 种图片类型全部 404），所以这里用**库里内容的海报**
    /// 拼一张：列合集（1 个请求）→ 逐合集取成员（每个 1 个请求，最多
    /// `libraryCoverCollectionLimit` 个）→ 取成员电影的海报。
    ///
    /// 为什么往下钻一层：合集库里装的是**合集**，而合集自身没有图（这正是本文件存在的
    /// 原因）；只有成员电影才有服务端海报。实测成员确实都在（EVA 2 部、中二病 2 部），
    /// 所以 2 个合集正好凑满 2×2。
    ///
    /// 只走服务端，**不需要 TMDB key** —— 库卡在首页一进来就要画，不该被「用户配没配
    /// TMDB」挡住。
    func resolveLibraryCoverIfNeeded(for library: MediaLibrary) async {
        guard library.primaryImageTag == nil else { return }
        if let sourceID = activeFileSourceID {
            let generation = sessionGeneration
            await resolveArtworkOnce(
                id: library.id,
                label: "文件媒体库封面解析失败 library=\(library.name)",
                isResolved: { (self.libraryCoverArt[library.id]?.count ?? 0) >= Self.libraryCoverCount },
                attempted: \.libraryCoverAttempted,
                inFlight: \.libraryCoverInFlight,
                concurrency: Self.libraryCoverConcurrency
            ) {
                let page = try await self.fileLibrary.page(.init(
                    sourceId: sourceID,
                    libraryId: library.id,
                    parentId: nil,
                    search: "",
                    startIndex: 0,
                    limit: 80,
                    sortBy: "dateAdded",
                    sortAscending: false
                ))
                guard self.fileLibrarySessionIsCurrent(generation, sourceID: sourceID) else { return false }
                var seen: Set<URL> = []
                let candidates: [URL] = page.items.compactMap { item -> URL? in
                    let projected = FileLibraryProjection.mediaItem(item)
                    guard let url = FileLibraryArtwork.imageURL(
                        forTag: projected.primaryImageTag ?? projected.backdropImageTag,
                        width: Self.libraryCoverWidth,
                        preferences: self.preferences
                    ) else { return nil }
                    return seen.insert(url).inserted ? url : nil
                }
                let picked = Array(candidates.shuffled().prefix(Self.libraryCoverCount))
                if !picked.isEmpty {
                    self.libraryCoverArt[library.id] = picked
                }
                // 只有凑齐 4 张才记账停止重试；不足 4 张时允许后续刮削产出更多海报后自动补齐。
                return picked.count >= Self.libraryCoverCount
            }
            return
        }
        guard let server else { return }
        let generation = sessionGeneration
        await resolveArtworkOnce(
            id: library.id,
            label: "媒体库封面解析失败 library=\(library.name)",
            isResolved: { self.libraryCoverArt[library.id] != nil },
            attempted: \.libraryCoverAttempted,
            inFlight: \.libraryCoverInFlight,
            concurrency: Self.libraryCoverConcurrency
        ) {
            let descriptor = MediaPageDescriptor(
                parentID: library.id, kinds: nil, recursive: true,
                sort: MediaItemsSort(field: .name, ascending: true),
                watchState: nil, searchTerm: nil)
            let itemLimit = library.collectionType == .boxsets
                ? Self.libraryCoverItemLimit
                : Self.libraryCoverPoolLimit
            guard let topPage = try await metadata.refreshPage(
                descriptor, startIndex: 0, limit: itemLimit) else {
                return false
            }
            let top = topPage.value
            guard sessionIsCurrent(generation, server: server) else { return false }

            // 成员请求有没有失败过（决定最后记不记账，见下）。
            var memberLookupFailed = false
            let urls: [URL]
            // 合集库：库里是「合集」而合集没有图，再往下取一层成员的海报。
            if library.collectionType == .boxsets {
                var perCollection: [[MediaItem]] = []
                for box in top.items.prefix(Self.libraryCoverCollectionLimit) {
                    do {
                        let memberPage = try await metadata.refreshCollectionMembers(itemID: box.id)
                        let members = memberPage?.value.items ?? []
                        perCollection.append(
                            members.prefix(4).filter { $0.primaryImageTag != nil })
                    } catch {
                        // **不能吞成「这个合集没海报」**：那会把一次断网记成「确定没有」，
                        // 库卡此后永久空白。标记后继续试下一个合集（前几个的海报仍然可用）。
                        memberLookupFailed = true
                    }
                }
                // **轮转取**：先每个合集各来一张，再回头取第二张——拼出来能同时代表
                // 多个合集，而不是被第一个合集的成员占满。
                var posters: [MediaItem] = []
                var index = 0
                while posters.count < Self.libraryCoverCount,
                      perCollection.contains(where: { $0.count > index }) {
                    for list in perCollection where list.count > index {
                        guard posters.count < Self.libraryCoverCount else { break }
                        posters.append(list[index])
                    }
                    index += 1
                }
                guard sessionIsCurrent(generation, server: server) else { return false }
                urls = posters.prefix(Self.libraryCoverCount).compactMap { item in
                    try? server.imageURL(itemID: item.id, type: .primary,
                                         maxWidth: Self.libraryCoverWidth, tag: item.primaryImageTag)
                }
            } else {
                // 非合集无图媒体库（如飞牛影视）：对齐本地媒体库兜底逻辑，从候选海报/背景图中去重随机抽取最多 4 张。
                var seen: Set<URL> = []
                let candidates: [URL] = top.items.compactMap { item -> URL? in
                    let target = item.primaryImageTag != nil
                        ? item.imageTarget(server, kind: .primary, width: Self.libraryCoverWidth)
                        : item.imageTarget(server, kind: .backdrop, width: Self.libraryCoverWidth)
                    guard let url = target.url else { return nil }
                    return seen.insert(url).inserted ? url : nil
                }
                urls = Array(candidates.shuffled().prefix(Self.libraryCoverCount))
            }
            if !urls.isEmpty {
                libraryCoverArt[library.id] = urls
            }
            // 确定结论 = 拼出来了（哪怕某个合集没拉到——画面已经可用），
            // 或一张都没有但**没有失败**（确定这个库没有可用的海报）。
            // 一张都没有、且有成员请求失败 → 不记账，下次进入可视区还要能再试。
            return !urls.isEmpty || !memberLookupFailed
        }
    }

    /// 库卡拼图最多几张。
    static let libraryCoverCount = 4
    /// 一个库最多列多少顶层条目来找海报（合集库用）。
    static let libraryCoverItemLimit = 12
    /// 无封面常规库（如飞牛影视）的随机抽样候选池大小。
    static let libraryCoverPoolLimit = 40
    /// 合集库最多往下钻几个合集（每个一次成员请求）。
    static let libraryCoverCollectionLimit = 4
    /// 库卡封面的取图宽度：与库卡原本请求服务端封面的档位一致（720）。
    static let libraryCoverWidth = 720
    /// 同时解析的库卡封面上限（首页一排库，别一次打满）。
    static let libraryCoverConcurrency = 2
}
