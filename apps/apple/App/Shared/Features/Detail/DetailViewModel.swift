import AppDesignKit
import CoreModel
import JellyfinKit
import MetadataKit
import OcPlayerCore
import SwiftUI

/// 详情页「同系列」轨道的一项：TMDB 合集里的 part 与它在本地片库里的条目。
///
/// `part` 始终来自 TMDB；`item` 是该片在当前片库里的可播放条目。片库没入库的
/// 电影 `item == nil`，配置 TMDB API Key 后可点入查看 TMDB 补全详情，
/// 播放按钮则按 MoviePilot 配置切换为「搜索下载」或不可交互的「未入库」。
struct MovieCollectionEntry: Identifiable, Equatable, Sendable {
    var part: TMDbCollectionPart
    var item: MediaItem?
    var id: String { item?.id ?? "tmdb:\(part.id)" }
}

/// 详情页主行动按钮（播放位）的解析状态。
enum DetailPrimaryAction: Equatable, Sendable {
    /// 本地可播条目（电影或已入库分集）。
    case play(label: String, progress: Double?, isResume: Bool)
    /// 未入库选项 + 用户已启用并登录 MoviePilot → 跳转 MoviePilot 搜索资源下载。
    case searchMoviePilot(query: String)
    /// 未入库选项 + 未启用或未登录 MoviePilot → 不可交互的「未入库」按钮。
    case notInLibrary
    /// 其它不可播放态（如合集容器或剧集尚无可选集）。
    case unavailable(label: String)
}

extension MediaItem {
    /// 未入库 TMDB 电影的合成条目前缀（非服务端 GUID，不与媒体库条目 id 相撞）。
    static let tmdbUncollectedMovieIDPrefix = "tmdb:movie:"
    /// 未入库 TMDB 季的合成条目前缀。
    static let tmdbUncollectedSeasonIDPrefix = "tmdb:season:"

    /// 若本条目是通过 TMDB 补全查看的未入库电影，返回其 TMDB movie id。
    var uncollectedTMDBMovieID: Int? {
        guard id.hasPrefix(Self.tmdbUncollectedMovieIDPrefix) else { return nil }
        let raw = id.dropFirst(Self.tmdbUncollectedMovieIDPrefix.count)
        guard let value = Int(raw), value > 0 else { return nil }
        return value
    }

    /// 若本条目是通过 TMDB 补全展示的未入库季，返回其季号。
    var uncollectedTMDBSeasonNumber: Int? {
        guard id.hasPrefix(Self.tmdbUncollectedSeasonIDPrefix) else { return nil }
        let raw = id.dropFirst(Self.tmdbUncollectedSeasonIDPrefix.count)
        guard let value = Int(raw), value > 0 else { return nil }
        return value
    }

    /// 是否为未入库的 TMDB 补全条目（不可直接播放，不请求服务端详情/媒体信息/已看标记）。
    var isUncollectedTMDBItem: Bool {
        uncollectedTMDBMovieID != nil || uncollectedTMDBSeasonNumber != nil
    }

    /// 从 TMDB 合集成员构造「未入库电影」初始条目，进入详情页后再由 `/movie/{id}` 补全完整信息。
    static func tmdbUncollectedMovie(from part: TMDbCollectionPart) -> MediaItem {
        let title = part.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = part.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = (title?.isEmpty == false ? title : original) ?? "未命名影片"
        let overview = part.overview?.trimmingCharacters(in: .whitespacesAndNewlines)
        return MediaItem(
            id: "\(tmdbUncollectedMovieIDPrefix)\(part.id)",
            name: displayTitle,
            originalTitle: original?.isEmpty == false ? original : nil,
            kind: .movie,
            overview: overview?.isEmpty == false ? overview : nil,
            year: part.year,
            communityRating: part.voteAverage.flatMap { $0 > 0 ? $0 : nil },
            tmdbID: String(part.id)
        )
    }

    /// 从 TMDB 剧集季摘要构造「未入库季」条目，供已配置 TMDB API Key 的用户切换查看。
    static func tmdbUncollectedSeason(from summary: SeasonSummary, seriesID: String) -> MediaItem {
        let trimmed = summary.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = trimmed.isEmpty ? "第 \(summary.seasonNumber) 季" : trimmed
        let overview = summary.overview?.trimmingCharacters(in: .whitespacesAndNewlines)
        return MediaItem(
            id: "\(tmdbUncollectedSeasonIDPrefix)\(summary.seasonNumber)",
            name: name,
            kind: .season,
            overview: overview?.isEmpty == false ? overview : nil,
            seriesID: seriesID,
            seasonNumber: summary.seasonNumber,
            childCount: summary.episodeCount
        )
    }
}

/// 电影详情页「章节」轨道的一项。`id` 就是章节在服务端列表里的下标，
/// 既做列表身份，也用来拼章节缩略图地址。
struct DetailChapter: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let startSeconds: Double
    let endSeconds: Double?
    let imageTag: String?

    /// 「0:00」「1:02:03」。章节起点是媒体时间，不是时长。
    var timeLabel: String {
        let total = max(Int(startSeconds.rounded(.down)), 0)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// 剧照轨道的一项（同一部片可以有多张）。`id` 用 TMDB file_path：同一条片的
/// 剧照路径不重复，且不随排序改变。
struct DetailStill: Identifiable, Hashable, Sendable {
    let path: String
    var id: String { path }
}

/// 详情页的数据面视图模型：详情/季/集/类似的加载、缓存与选中态。
///
/// 从 `DetailView` 抽出（原 19 个 @State + 5 个加载方法摊在视图里）。
/// 视图只留布局与交互编排；所有「拉什么、怎么缓存、默认选哪季哪集」都在这里，
/// 可脱离 SwiftUI 直接测。
///
/// `attach(_:)` 而不是 init 注入 AppModel：SwiftUI 视图的 init 拿不到 @Environment，
/// VM 在 `.task` 里补挂；所有加载方法以 `app?.server` 为守卫，未挂载 = 不请求。
@MainActor
@Observable
final class DetailViewModel {
    let item: MediaItem
    private weak var app: AppModel?
    @ObservationIgnored private var attachedSessionGeneration: Int?
    @ObservationIgnored private var isPageActive = false

    // MARK: - 数据状态

    var detail: MediaItem? {
        didSet {
            // 详情落地是「迟到补锁」的一个正式时点：列表带来的条目常常不带 backdrop
            // tag，解析那一刻因此算不出图、什么都没锁。详情一落地 tag 就有了，这里补锁。
            // 见 `lockBackdropTargetsIfNeeded()`。
            lockBackdropTargetsIfNeeded()
        }
    }
    var seasons: [MediaItem] = [] {
        didSet { rebuildDisplaySeasons() }
    }
    /// 供季选择器展示的季列表：本地季 + TMDB 补全的未入库季（仅配置了 TMDB API Key 且开启占位时追加）。
    private(set) var displaySeasons: [MediaItem] = []
    /// 库内分集（服务端事实）。**占位永远不进这个数组**——它会流进播放、已看标记、
    /// 连播与详情快照，混进假条目就等于每一处都要再加一道「这是不是真的」判断。
    var episodes: [MediaItem] = [] {
        didSet { rebuildEpisodeSlots() }
    }
    /// 选集轨道（库内条目 + 库里没有的集的占位）。视图只渲染这个。
    ///
    /// 存成派生状态而不是计算属性：一千集的季每次 body 求值都重排一次是白费。
    private(set) var episodeSlots: [EpisodeSlot] = []
    /// 选集轨道的分区（默认每 30 集一段，见 `EpisodeChunker`）。
    ///
    /// 视图渲染分区条与当前段，而不是自己在 body 里切：与 `episodeSlots` 同一个理由——
    /// 一千集的季每次 body 求值都重切一遍是白费。它与 `episodeSlots` 恒由同一个出口
    /// （`rebuildEpisodeSlots`）一起重算，两者永远对同一份 slots 成立。
    private(set) var episodeChunks: [EpisodeChunk] = []
    /// 本次停留期间已经拉过的季 → 集列表。来回切季不重拉、不闪 loading。
    /// `load()`（换条目）时整体清空。
    var episodesBySeason: [String: [MediaItem]] = [:]
    /// 每季各自记住用户选中的那一集：切走再切回来选中项还在。
    var selectedEpisodeBySeason: [String: MediaItem.ID] = [:]
    var similar: [MediaItem] = []
    /// 合集成员（`/Items?parentId=<合集id>&recursive=false`）。只有合集才会去拉。
    ///
    /// 服务端本来就有这条能力（实测 Jellyfin 12.1.0：`parentId=<合集id>&recursive=false`
    /// 返回全部成员电影），此前 App **一次都没调用过** —— 于是「合集」在详情页里
    /// 只是一个空壳：没有成员列表，主按钮还会把合集自己的 id 送去协商播放。
    var collectionMembers: [MediaItem] = [] {
        didSet { lockBackdropTargetsIfNeeded() }
    }
    /// 服务端报的成员总数（合集可能大于一页）；nil = 还没拉到 / 服务端没给。
    private(set) var collectionMembersTotalCount: Int?
    var isLoadingMembers = false
    var membersLoadError: String?
    private var membersNextStartIndex = 0

    /// 当前电影所属 TMDB 合集里的电影（含当前条目），按上映日期排序。
    ///
    /// 与 `collectionMembers`（服务端 BoxSet 的成员，用于合集详情页）是两件事：
    /// 这里是**电影详情页**的「同系列电影」轨道，数据来自电影 overlay 的
    /// `collectionID` → `/collection/{id}` 的 `parts`，再按每条 `movie/{id}` 反查
    /// 本地片库条目。**所有 part 都进入这个数组**：映射不到本地条目的 part 是
    /// 「未入库」占位，不能因为片库里没有就把它从 TMDB 的系列列表里删掉。
    private(set) var movieCollectionEntries: [MovieCollectionEntry] = []
    /// TMDB 合集名（如「福音战士新剧场版（系列）」）。nil = 不是合集 / 还没拉到。
    private(set) var movieCollectionTitle: String?

    /// 电影当前片源的章节（服务端按文件解析出的 `Chapters`）。
    /// 空 = 没有章节（视图据此整栏不渲染）；非电影不走这条请求。
    private(set) var chapters: [DetailChapter] = []

    var selectedSeasonID: String?
    var selectedEpisodeID: MediaItem.ID?
    /// 横向选集箭头滚动的锚点（可与选中集不同：只滚列表不改选中）。
    var episodeScrollFocusID: MediaItem.ID?
    var isLoading = false
    var loadError: String?
    var isLoadingEpisodes = false
    var episodeLoadError: String?
    /// 播放退出后的静默刷新任务：离页时由视图取消。
    var reloadAfterPlaybackTask: Task<Void, Never>?
    /// 章节加载任务。**不挂在详情页的 `.task` 上**：macOS 26 的 `.task` 可能在其它的
    /// 网络 await 途中被取消且不再重启，章节请求若跟着取消，章节栏就要等整页重建。
    /// 这里用页内非结构化任务，离页 / 下一轮加载时才取消；`load()` 末尾只等它的结果。
    @ObservationIgnored private var movieChaptersTask: Task<Void, Never>?
    /// 集列表取消后的静默补拉任务（见 `scheduleEpisodeReloadAfterCancellation`）。
    /// 真离页时由视图撤掉；被盖页不发 onDisappear（macOS 26 实测），被盖场景
    /// 补拉照跑——正是要救的场景。
    var episodeReloadTask: Task<Void, Never>?
    /// 详情首拉被页面生命周期取消后的静默补拉。真离页时由视图撤掉。
    var detailReloadTask: Task<Void, Never>?
    /// 季 TMDB 叠加层的单飞去重状态：`load()` 与视图 `.task(id: selectedSeasonID)` 会并发触发
    /// 同一季读取，合并成一次读库与解码，避免 80KB+ 长番季数据被重复反序列化与双次刷新视图。
    @ObservationIgnored private var seasonOverlayTask: Task<Void, Never>?
    @ObservationIgnored private var seasonOverlayTaskKey: String?
    @ObservationIgnored private var completedSeasonOverlayKey: String?
    /// 当前详情页生命周期内快照下来的 TMDB 端点，避免选集每张卡渲染时重复读 UserDefaults。
    @ObservationIgnored private var tmdbEndpoints: TMDbEndpoints = TMDbEndpointSettings().endpoints
    /// 补拉防风暴计数：同一轮访问最多补拉 2 次（成功 / 换季 / 重进页复位）。
    private(set) var episodeReloadAttemptCount = 0
    private(set) var detailReloadAttemptCount = 0

    /// 正在展示的内容**没能**被网络确认（离线 / 服务端出错）。
    ///
    /// nil = 显示的是刚拉到的或本会话内的数据；非 nil = 刷新失败、页面内容是缓存。
    /// 详情页据此在简介下方摆一行「离线 · 数据更新于 X 前」。
    private(set) var staleNotice: StaleContentNotice?

    /// 当前展示内容的写入时间（仓储快照时间，用于「更新于 X 前」）。
    private var cachedContentFetchedAt: Date?
    /// 详情快照的会话内新鲜度。与仓储内存快照配合：磁盘来源一律视为需要网络确认。
    static let detailFreshness: TimeInterval = 5 * 60
    /// 合集成员上一页是否满页（总数未知时判断还能不能翻）。
    private var membersLastPageWasFull = false

    /// 本次访问的进页快照与已就绪条目图；视图只消费已解码像素。
    let backdropArtwork: DetailBackdropArtwork
    /// 头图画幅方向：桌面/iPad 宽屏取横版剧照，iPhone 竖屏取竖版海报。
    let heroOrientation: DetailHeroOrientation

    var shown: MediaItem { detail ?? item }

    /// 本页展示的是否是未入库的 TMDB 补全条目（例如从同系列电影点进来的未入库电影）。
    var isUncollectedItem: Bool { item.uncollectedTMDBMovieID != nil }

    /// 用户是否配置了 TMDB API Key，允许点击查看未入库选项（剧集分集、未入库季、同系列未入库电影）。
    var canInspectUncollectedItems: Bool { app?.tmdb.isConfigured == true }

    /// 当前选中的季。视图与 TMDB 取数都用它（包含 TMDB 补全的未入库季）。
    var selectedSeason: MediaItem? {
        displaySeasons.first { $0.id == selectedSeasonID }
            ?? seasons.first { $0.id == selectedSeasonID }
    }

    /// 当前选中的本地分集（选中未入库占位集时为 nil）。
    var selectedEpisode: MediaItem? {
        guard let selectedEpisodeID else { return nil }
        return episodes.first { $0.id == selectedEpisodeID }
    }

    /// 当前选中的未入库分集占位（选中本地分集或未选中时为 nil）。
    var selectedEpisodePlaceholder: EpisodePlaceholder? {
        guard let selectedEpisodeID else { return nil }
        return episodeSlots.first(where: { $0.id == selectedEpisodeID })?.placeholder
    }

    /// 当前可播放的本地条目：电影为自身（未入库或不可用时为 nil），剧集为当前选中的可用本地分集。
    var playableItem: MediaItem? {
        guard !isUncollectedItem else { return nil }
        switch shown.kind {
        case .series:
            guard let episode = selectedEpisode, episode.playable else { return nil }
            return episode
        case .boxSet:
            return nil
        default:
            return shown.playable ? shown : nil
        }
    }

    /// 当前所看 / 所选的是否属于未入库选项（未入库电影、未入库分集或未入库季）。
    var isViewingUncollectedContent: Bool {
        if isUncollectedItem { return true }
        if shown.kind == .series {
            if selectedEpisodePlaceholder != nil { return true }
            if selectedSeason?.uncollectedTMDBSeasonNumber != nil { return true }
        }
        return false
    }

    /// 供 MoviePilot 搜索使用的关键词：优先展示名，缺省回落原名。
    var moviePilotSearchQuery: String {
        let preferred = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preferred.isEmpty { return preferred }
        return shown.name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 同系列电影轨道的选中项 id（本地电影用条目 id，未入库电影用 `tmdb:<id>`）。
    var selectedMovieCollectionEntryID: String {
        if let tmdbID = item.uncollectedTMDBMovieID {
            return "tmdb:\(tmdbID)"
        }
        return shown.id
    }

    /// 解析详情页主按钮（原播放按钮）的状态与文案。
    func primaryAction(
        moviePilotEnabled: Bool,
        moviePilotAuthenticated: Bool
    ) -> DetailPrimaryAction {
        if isViewingUncollectedContent {
            let query = moviePilotSearchQuery
            if moviePilotEnabled, moviePilotAuthenticated, !query.isEmpty {
                return .searchMoviePilot(query: query)
            }
            return .notInLibrary
        }
        guard let playable = playableItem else {
            let isMissingAsset = !shown.playable
                || (shown.kind == .series && selectedEpisode?.playable == false)
            return .unavailable(label: isMissingAsset ? "文件不可用" : "播放")
        }
        if let state = playable.playState, !state.played, state.positionSeconds >= 30 {
            let progress: Double?
            if state.percentage > 0 {
                progress = min(max(state.percentage, 0), 1)
            } else if let runtime = playable.runtimeSeconds, runtime > 0 {
                progress = min(max(state.positionSeconds / runtime, 0), 1)
            } else {
                progress = nil
            }
            return .play(
                label: "继续 \(Self.resumeClock(state.positionSeconds))",
                progress: progress,
                isResume: true
            )
        }
        return .play(label: "播放", progress: nil, isResume: false)
    }

    static func resumeClock(_ seconds: Double) -> String {
        let elapsed = max(Int(seconds), 0)
        return String(
            format: "%02d:%02d:%02d",
            elapsed / 3_600,
            (elapsed % 3_600) / 60,
            elapsed % 60
        )
    }

    // MARK: - TMDB 补全

    /// 当前展示的 TMDB 叠加数据。nil = 没有（未配置 / 没匹配上 / 还没拉到）。
    ///
    /// 是**独立存储**而不是把 TMDB 字段写进 `detail`：服务端数据是「当前事实」，
    /// TMDB 是可选增强，混在一起后「关掉 TMDB」就得把改过的字段改回去——而那时
    /// 已经不知道原值了（见 `TMDbOverlay` 的类型注释）。
    private(set) var tmdbOverlay: TMDbOverlay? {
        didSet {
            // 后台补齐到 TMDB 图时的「迟到补锁」时点：解析那一刻本机没有 TMDB 缓存
            // 的话，这是唯一还能拿到最终那张的机会。同样是首次非空即锁、之后不改口。
            lockBackdropTargetsIfNeeded()
            rebuildDisplaySeasons()
        }
    }

    /// 文件媒体库原始条目与季记录（供永久 TMDB overlay 与手动匹配使用）。
    private(set) var fileLibraryItem: OcpFileLibrary.Item?
    @ObservationIgnored private var fileLibrarySeasonItems: [String: OcpFileLibrary.Item] = [:]

    /// 首帧背景图用的 overlay 是否已经读过（真/假决定 `backdropTarget` 能不能锁定）。
    ///
    /// 为什么需要这个标志：锁定必须发生在**解析完成之后**，否则详情还没落地时
    /// `shown` 是列表条目、`resolveBackdropTarget` 可能给出 nil 或服务端图，
    /// 早早锁死就永远看不到 TMDB 那张了。见 `backdropTarget(width:)`。
    var isBackdropSourceResolved: Bool { backdropLatch.isResolved }

    /// 「先解析、再上屏、之后锁定」的状态机（语义与实测来历见 `BackdropSourceLatch`）。
    ///
    /// `@ObservationIgnored`：它是**内部解析状态**，不是视图要观察的东西（视图要的是最终
    /// URL）。不标的话，任何写入都会被 `@Observable` 记成对象变更 —— 这正是 2026-11-03
    /// 详情页死循环的成因之一，见 `backdropTarget(width:)` 的说明。
    @ObservationIgnored
    private var backdropLatch = BackdropSourceLatch()

    /// 解析完成后首个非空横版背景来源；只由解析及数据落地时的锁定函数写入。
    /// `backdropTarget(width:)` 只读，不能在 SwiftUI body 求值时改状态。
    @ObservationIgnored
    private var lockedBackdropTargets: [Int: BackdropSourceLatch.Target] = [:]

    /// 竖屏头图（iPhone）锁定槽位；与横版 `lockedBackdropTargets` 分开，
    /// 避免 16:9 电影正片缩略卡错拿到竖版海报。
    @ObservationIgnored
    private var lockedPortraitHeroTargets: [Int: BackdropSourceLatch.Target] = [:]

    /// `backdropTarget` 会被视图按这些宽度档取值；解析时一次性全部锁好。
    private static let backdropWidthBuckets: [Int] = {
        var buckets: Set<Int> = [800, 1600]
        buckets.insert(DetailAmbienceImage.urlWidth)
        return buckets.sorted()
    }()

    /// 观测钩子：详情内容**落地上屏那一刻**（`applyDetailContent` 第一行）回调一次。
    ///
    /// 存在的唯一理由是给「先解析、再上屏」那条顺序断言一个观测点：`applyDetailContent`
    /// 是详情内容进入各展示状态的唯一入口（内存命中、磁盘命中、网络刷新三条分支都经过），
    /// 因此「它被调用的那一刻 `isBackdropSourceResolved` 已经是 true」才是顺序本身，
    /// 而不是「`resolveBackdropSource()` 被调用过」那种名不副实的断言（2026-11-03 review）。
    ///
    /// **默认 nil = 生产等价、零行为**。`@ObservationIgnored`：与 `backdropLatch` 同理，
    /// 挂观测钩子不该让视图因为「测试脚手架字段变了」而重算。
    @ObservationIgnored
    var onApplyDetailContent: (@MainActor () -> Void)?

    /// 当前**选中那一季**的 TMDB 叠加数据（含该季每一集的标题/简介）。
    ///
    /// 与 `tmdbOverlay`（剧集级）分开：两者来源不同（剧集级靠剧的对应、季靠
    /// `tv/{剧id}/season/{季号}`），生命周期也不同——切季就要换，而剧集级不动。
    private(set) var tmdbSeasonOverlay: TMDbOverlay? {
        didSet { rebuildEpisodeSlots() }
    }

    /// Bangumi 兜底候选（由 `BangumiChapterSection` 递上来，见 `acceptBangumiCandidates`）。
    ///
    /// **按季失效**：换季 / 重进页时清空（见 `selectSeason` 与 `load`），否则旧季的章节
    /// 会跟新季的季号拼在一起，算出错号的占位卡。
    private var bangumiCandidates: [EpisodeCandidate] = [] {
        didSet { rebuildEpisodeSlots() }
    }

    /// 叠加后的展示值。视图一律走这几个，不直接读 `shown`。
    ///
    /// 之所以全部收在 VM 里而不是视图各处自算：策略（文本优先 / 图片只补缺）是
    /// **可测逻辑**，摊进视图就没法用件测它了。
    var displayName: String {
        guard let tmdbOverlay else { return shown.name }
        // 合集的**名字是用户自己的标签**（他在 Jellyfin 里建合集时起的），不是作品的
        // 正式标题，所以不给 TMDB 顶替、只在服务端名为空时用 TMDB 补上。
        // 实测两者会不一样：Jellyfin「新世纪福音战士新剧场版（系列）」
        // vs TMDB「福音战士新剧场版（系列）」，顶替会让页面标题与侧栏/合集库对不上。
        let preferTMDb = shown.kind == .boxSet ? false : (app?.tmdb.preferText ?? true)
        return tmdbOverlay.displayTitle(serverValue: shown.name, preferTMDb: preferTMDb)
    }

    /// 页面简介。
    ///
    /// **选中某季时优先显示该季简介**（取不到再回落剧集简介）。用户实测指出：
    /// 切季之后简介一动不动，而 TMDB 的季简介就在手上。回落是必须的——
    /// 不少季在 TMDB 上没有简介，若直接替换会让整段文字凭空消失。
    var displayOverview: String? {
        let preferTMDb = app?.tmdb.preferText ?? true
        if let seasonOverview = seasonOverviewText(preferTMDb: preferTMDb) {
            return seasonOverview
        }
        guard let tmdbOverlay else { return shown.overview }
        return tmdbOverlay.displayOverview(serverValue: shown.overview, preferTMDb: preferTMDb)
    }

    /// 选中季的简介（TMDB 优先 / 服务端补缺）。nil = 该季没有任何简介可用。
    private func seasonOverviewText(preferTMDb: Bool) -> String? {
        guard let season = selectedSeason else { return nil }
        let server = season.overview
        if let overlay = tmdbSeasonOverlay {
            return overlay.displayOverview(serverValue: server, preferTMDb: preferTMDb)
        }
        guard let server, !server.isEmpty else { return nil }
        return server
    }

    // MARK: - 分集展示值（TMDB 优先）

    /// 分集标题。服务端那种「第 9 集」的占位名会被 TMDB 的真标题顶掉。
    func displayEpisodeTitle(_ episode: MediaItem) -> String {
        guard let overlay = tmdbSeasonOverlay, let number = episode.episodeNumber else {
            return episode.name
        }
        return overlay.displayEpisodeTitle(number: number, serverValue: episode.name,
                                           preferTMDb: app?.tmdb.preferText ?? true)
    }

    /// 分集简介（分集卡片拿它做 tooltip）。
    func displayEpisodeOverview(_ episode: MediaItem) -> String? {
        guard let overlay = tmdbSeasonOverlay, let number = episode.episodeNumber else {
            return episode.overview
        }
        return overlay.displayEpisodeOverview(number: number, serverValue: episode.overview,
                                              preferTMDb: app?.tmdb.preferText ?? true)
    }

    var displayGenres: [String] {
        guard let tmdbOverlay else { return shown.genres }
        return tmdbOverlay.displayGenres(serverValue: shown.genres,
                                         preferTMDb: app?.tmdb.preferText ?? true)
    }

    var displayRating: Double? {
        guard let tmdbOverlay else { return shown.communityRating }
        return tmdbOverlay.displayRating(serverValue: shown.communityRating,
                                         preferTMDb: app?.tmdb.preferText ?? true)
    }

    var displayCast: [MediaItem.Person] {
        guard let tmdbOverlay else { return shown.cast }
        return tmdbOverlay.displayCast(serverValue: shown.cast,
                                       preferTMDb: app?.tmdb.preferText ?? true)
    }

    // MARK: - 剧照（TMDB `images.backdrops`）

    /// 当前条目的剧照路径。新数据用 `backdrops` 列表；旧缓存没有这个字段时
    /// 退回单张 `backdrop_path`——不能因为缓存是升级前写的就把整栏藏掉。
    var stillPaths: [String] {
        Self.stillPaths(from: tmdbOverlay)
    }

    /// 剧照列表的纯逻辑入口（视图模型 / 单测共用）：去重并保留顺序；
    /// 老缓存的 `backdropPath` 只在列表为空时兜底一张。
    static func stillPaths(from overlay: TMDbOverlay?) -> [String] {
        guard let overlay else { return [] }
        var seen = Set<String>()
        let candidates = overlay.backdropPaths.isEmpty
            ? [overlay.backdropPath].compactMap { $0 }
            : overlay.backdropPaths
        return candidates.filter { path in
            !path.isEmpty && seen.insert(path).inserted
        }
    }

    var stills: [DetailStill] { stillPaths.map(DetailStill.init(path:)) }
    var hasStills: Bool { !stillPaths.isEmpty }

    /// 剧照取图目标：TMDB CDN 免鉴权，不带服务端凭证。使用 VM 缓存端点，避免渲染每张卡重复读 UserDefaults。
    func stillTarget(path: String, width: Int) -> (url: URL?, authHeader: String?) {
        (TMDbImageSize.url(path: path, requestedWidth: width, endpoints: tmdbEndpoints), nil)
    }

    // MARK: - 同系列电影（TMDB 合集）

    /// 至少有两部电影时才叫「同系列」，否则保留原来的单片「正片」卡。
    /// 成员可以是未入库的 TMDB 占位（用户可在开启 TMDB 时看到完整系列）。
    var hasMovieCollection: Bool { movieCollectionEntries.count > 1 }

    /// 同系列轨道的标题：合集名优先，缺名时用「系列电影」兜底。
    var movieCollectionSectionTitle: String {
        let title = movieCollectionTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "系列电影" : title
    }

    /// 轨道项对应的最新本地条目；nil = 片库没有这部电影（TMDB 占位项）。
    ///
    /// 当前这一项必须读 `shown`（详情 / 已看状态 / 播放进度会刷新它），不能用建表时
    /// 抓的 `entry.item` 快照，否则播完返回后卡片上的进度会停在旧值。
    func movieCollectionItem(for entry: MovieCollectionEntry) -> MediaItem? {
        guard let item = entry.item else { return nil }
        return item.id == shown.id ? shown : item
    }

    /// 电影卡标题。与详情页主标题同一套文本策略：TMDB 优先可关，关掉只补空。
    func movieCollectionDisplayTitle(for entry: MovieCollectionEntry) -> String {
        let serverTitle = movieCollectionItem(for: entry)?.name ?? ""
        let tmdbTitle = entry.part.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tmdbTitle, !tmdbTitle.isEmpty else {
            let fallback = serverTitle.isEmpty
                ? (entry.part.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
                : serverTitle
            return fallback.isEmpty ? "未命名影片" : fallback
        }
        if app?.tmdb.preferText ?? true { return tmdbTitle }
        return serverTitle.isEmpty ? tmdbTitle : serverTitle
    }

    /// 电影卡 tooltip 简介。规则同标题。
    func movieCollectionOverview(for entry: MovieCollectionEntry) -> String? {
        let serverOverview = movieCollectionItem(for: entry)?.overview
        let tmdbOverview = entry.part.overview?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tmdbOverview, !tmdbOverview.isEmpty else { return serverOverview }
        if app?.tmdb.preferText ?? true { return tmdbOverview }
        return (serverOverview?.isEmpty == false) ? serverOverview : tmdbOverview
    }

    /// 电影卡 16:9 横版图：TMDB 合集 part 的 backdrop → 本地条目的横版图。
    ///
    /// 与详情页背景同一个图片策略：默认 TMDB 优先（`replaceExistingImages`），
    /// 关掉时服务端已有图就不换。TMDB 图免鉴权，不能带服务端凭证。
    func movieCollectionThumbTarget(
        for entry: MovieCollectionEntry, width: Int
    ) -> (url: URL?, authHeader: String?) {
        let serverTarget = movieCollectionItem(for: entry)?
            .homeStillImageTarget(app?.server, width: width)
            ?? (url: nil, authHeader: nil)
        let policy = app?.tmdbImagePolicy ?? TMDbImagePolicy()
        guard let tmdbURL = TMDbImageSize.url(path: entry.part.backdropPath, requestedWidth: width, endpoints: tmdbEndpoints)
        else {
            // 未入库的占位没有本地条目兜底：背景缺图时用 TMDB 竖版海报填上 16:9 卡位。
            if entry.item == nil,
               let posterURL = TMDbImageSize.url(path: entry.part.posterPath, requestedWidth: width, endpoints: tmdbEndpoints) {
                return (posterURL, nil)
            }
            return serverTarget
        }
        if policy.replacesExisting || serverTarget.url == nil {
            return (tmdbURL, nil)
        }
        return serverTarget
    }

    /// 海报取图目标：服务端缺图（或用户允许顶替）时回落到 TMDB。
    ///
    /// 走 `MediaItem.imageTarget`（App 层既有的取图链）而不是自己拼 URL：
    /// 那条链已经处理了「哪张图、带不带 tag」这些 Jellyfin 侧的细节。
    func posterTarget(width: Int) -> (url: URL?, authHeader: String?) {
        let policy = app?.tmdbImagePolicy ?? TMDbImagePolicy()
        let serverTarget = shown.imageTarget(app?.server, kind: .primary, width: width)
        let url = DisplayMetadata.posterURL(serverURL: serverTarget.url, overlay: tmdbOverlay,
                                           requestedWidth: width, policy: policy, endpoints: tmdbEndpoints)
        // TMDB 的图**免鉴权**：给它带服务端凭证既无意义、也把凭证多送一处。
        return (url, DisplayMetadata.isTMDbImage(url, endpoints: tmdbEndpoints) ? nil : serverTarget.authHeader)
    }

    /// 演员头像取图目标。
    ///
    /// TMDB 补的演员**不能**用它的 `Person.id` 去问服务端要图：那个 id 在服务端不存在，
    /// 实测返回 400，于是每个演员一张破图 + 一次白打的请求（一页最多 20 个）。
    /// 这里优先走 TMDB CDN（免鉴权），取不到才回落到服务端的演员图。
    func castImageTarget(for person: MediaItem.Person, width: Int) -> (url: URL?, authHeader: String?) {
        if let path = tmdbOverlay?.profilePath(forPersonID: person.id),
           let url = TMDbImageSize.url(path: path, requestedWidth: width, endpoints: tmdbEndpoints) {
            return (url, nil)
        }
        // TMDB 补全的演员 id 在服务端不存在（实测 `/Items/tmdb-xxxx/Images/Primary` → 400）。
        // 没有头像路径时直接放弃，绝不能回落到媒体服务器。
        guard !person.id.hasPrefix(TMDbOverlay.tmdbPersonPrefix) else { return (nil, nil) }
        // 回落：服务端的演员图（服务端确实有这个演员 id 时才有效）。
        guard let server = app?.server,
              let url = try? server.imageURL(itemID: person.id, type: .primary,
                                             maxWidth: width, tag: nil)
        else { return (nil, nil) }
        return (url, server.authorizationHeader)
    }

    /// 标题 ClearLogo 取图目标：未入库条目（没有服务端 logo）也能拿到 TMDB 的 ClearLogo。
    ///
    /// 服务端已有的 logo 按同一套 `TMDbImagePolicy` 决定是否被 TMDB 顶替；TMDB 没有 logo 时
    /// 回落服务端。TMDB 图**免鉴权**：`authHeader` / `cacheScope` 必须为 nil，绝不能把媒体
    /// 服务器的凭证或缓存作用域带给 CDN。
    func logoTarget(maxWidth: Int) -> (url: URL?, authHeader: String?, cacheScope: String?) {
        let policy = app?.tmdbImagePolicy ?? TMDbImagePolicy()
        let serverTarget: (url: URL?, authHeader: String?) = shown.logoImageTag != nil
            ? shown.imageTarget(app?.server, kind: .logo, width: maxWidth)
            : (nil, nil)
        let url = DisplayMetadata.logoURL(
            serverURL: serverTarget.url,
            overlay: tmdbOverlay,
            requestedWidth: maxWidth,
            policy: policy,
            endpoints: tmdbEndpoints
        )
        if DisplayMetadata.isTMDbImage(url, endpoints: tmdbEndpoints) {
            return (url, nil, nil)
        }
        return (url, serverTarget.authHeader, app?.server?.profile.imageCacheScope)
    }

    /// 分集剧照取图目标：**能用 TMDB 的 `still_path` 就用**。
    ///
    /// 服务端没有剧照时（新入库、刮削器没跑到）TMDB 能补上；而按当前默认策略
    /// （TMDB 优先）即便服务端有也以 TMDB 为准。回落链与服务端那条一致：
    /// 剧照 → 主图 → 占位（不用剧集海报，那会让人以为配错了集）。
    func episodeThumbTarget(for episode: MediaItem, width: Int) -> (url: URL?, authHeader: String?) {
        let serverTarget = episode.episodeThumbTarget(app?.server, width: width)
        let policy = app?.tmdbImagePolicy ?? TMDbImagePolicy()
        guard policy.replacesExisting || serverTarget.url == nil,
              let number = episode.episodeNumber,
              let path = tmdbSeasonOverlay?.episodeStillPath(number: number),
              let url = TMDbImageSize.url(path: path, requestedWidth: width, endpoints: tmdbEndpoints)
        else { return serverTarget }
        // TMDB 的图**免鉴权**：给它带服务端凭证既无意义、也把凭证多送一处。
        return (url, nil)
    }

    /// 本次访问锁定的横版背景来源（供 PC/iPad 头图与 16:9 电影正片卡使用）。
    /// 先读本机 TMDB 缓存，再锁定第一张非空图；后续补齐可填补空档，不替换已锁定来源。
    func backdropTarget(width: Int) -> (url: URL?, authHeader: String?) {
        let target = landscapeBackdropTarget(width: width)
        return (target.url, target.authHeader)
    }

    /// 本次访问锁定的详情页头图目标：
    /// - `.landscape`（PC / iPad）：与 `backdropTarget(width:)` 同源；
    /// - `.portrait`（iPhone）：无字竖版海报 → 常规竖版海报 → 合集成员竖版海报 → 横版背景兜底。
    func heroArtworkTarget(width: Int) -> BackdropSourceLatch.Target {
        guard backdropLatch.isResolved else { return BackdropSourceLatch.Target(url: nil, authHeader: nil) }
        if heroOrientation == .portrait {
            if let cached = lockedPortraitHeroTargets[width] {
                return cached
            }
            return resolvePortraitHeroTarget(width: width)
        }
        return landscapeBackdropTarget(width: width)
    }

    private func landscapeBackdropTarget(width: Int) -> BackdropSourceLatch.Target {
        // 解析前不发出条目图；视图延续已冻结的入场快照。
        guard backdropLatch.isResolved else { return BackdropSourceLatch.Target(url: nil, authHeader: nil) }
        // 解析完成后读缓存；缓存未命中时**只算不写**。
        if let cached = lockedBackdropTargets[width] {
            return cached
        }
        return resolveLandscapeBackdropTarget(width: width)
    }

    /// 横版背景图取图规则（未加锁定）。
    private func resolveLandscapeBackdropTarget(width: Int) -> BackdropSourceLatch.Target {
        let target = DetailBackdropSource.resolveLandscape(
            item: shown, server: app?.server, overlay: tmdbOverlay,
            policy: app?.tmdbImagePolicy ?? TMDbImagePolicy(), width: width
        )
        if target.url != nil { return target }
        // 合集专用兜底：服务端与 TMDB 都没有背景图时，用**第一个成员的背景图**。
        // 合集本身在服务端就是没有图的容器（实测 `ImageTags: {}`），而它的成员是正常
        // 电影、海报背景一应俱全 —— jellyfin-web 对合集卡也是这么做的（拿子项的图顶上）。
        // 只在合集上生效：电影/剧集缺背景图时不该擅自拿别人的图。
        return collectionBackdropFallback(width: width)
    }

    /// 竖版头图取图规则（未加锁定）：自身/TMDB 竖版海报 → 合集成员竖版海报 → 横版背景兜底。
    private func resolvePortraitHeroTarget(width: Int) -> BackdropSourceLatch.Target {
        let portrait = DetailBackdropSource.resolvePortrait(
            item: shown, server: app?.server, overlay: tmdbOverlay,
            policy: app?.tmdbImagePolicy ?? TMDbImagePolicy(), width: width
        )
        if portrait.url != nil { return portrait }
        let memberPoster = collectionPosterFallback(width: width)
        if memberPoster.url != nil { return memberPoster }
        return resolveLandscapeBackdropTarget(width: width)
    }

    /// 在详情内容落地前读取本机 TMDB 缓存（无网络），随后开放来源锁定。
    /// 没有缓存时按图片策略使用服务端图；迟到的 TMDB 留给下次访问。
    /// 保持内部可见，供来源锁定与加载顺序测试直接驱动。
    func resolveBackdropSource() async {
        // 未 attach 也完成解析状态，避免来源永远悬而未决。
        if let app {
            setTMDbOverlay(await app.tmdbOverlay(for: item))
        }
        backdropLatch.markResolved()
        lockBackdropTargetsIfNeeded()
    }

    /// 只在状态变更点补锁非空图，绝不放回视图求值路径。
    /// 已锁档位不覆盖；列表缺 tag、迟到详情和合集成员均遵守同一规则。
    private func lockBackdropTargetsIfNeeded() {
        guard backdropLatch.isResolved else { return }
        for width in Self.backdropWidthBuckets {
            if lockedBackdropTargets[width] == nil {
                let resolved = resolveLandscapeBackdropTarget(width: width)
                if resolved.url != nil {
                    lockedBackdropTargets[width] = resolved
                }
            }
            if heroOrientation == .portrait, lockedPortraitHeroTargets[width] == nil {
                let resolved = resolvePortraitHeroTarget(width: width)
                if resolved.url != nil {
                    lockedPortraitHeroTargets[width] = resolved
                }
            }
        }
    }

    /// 合集横版背景兜底：第一个**带背景图**的成员。非合集 / 没有这样的成员时返回空目标。
    private func collectionBackdropFallback(width: Int) -> BackdropSourceLatch.Target {
        guard shown.kind == .boxSet,
              let member = collectionMembers.first(where: { $0.backdropImageTag != nil })
        else { return BackdropSourceLatch.Target(url: nil, authHeader: nil) }
        let target = member.imageTarget(app?.server, kind: .backdrop, width: width)
        return BackdropSourceLatch.Target(
            url: target.url, authHeader: target.authHeader, cacheScope: app?.activeImageCacheScope
        )
    }

    /// 合集竖版封面兜底：第一个**带主海报**的成员。非合集 / 没有这样的成员时返回空目标。
    private func collectionPosterFallback(width: Int) -> BackdropSourceLatch.Target {
        guard shown.kind == .boxSet,
              let member = collectionMembers.first(where: { $0.primaryImageTag != nil })
        else { return BackdropSourceLatch.Target(url: nil, authHeader: nil) }
        let target = member.imageTarget(app?.server, kind: .primary, width: width)
        return BackdropSourceLatch.Target(
            url: target.url, authHeader: target.authHeader, cacheScope: app?.activeImageCacheScope
        )
    }

    /// 这个页面有没有可用的背景图（决定详情页走「氛围布局」还是「老横幅布局」）。
    ///
    /// 三个来源，任一成立即可：服务端背景图 tag、TMDB 叠加层的背景图、合集的成员兜底。
    /// **必须与 `backdropTarget` 判定一致**：早先视图只看 `shown.backdropImageTag`
    /// （服务端那个），于是「只有 TMDB 有背景图」的条目会走氛围布局却画不出图。
    var hasBackdrop: Bool {
        if shown.backdropImageTag != nil { return true }
        if let path = tmdbOverlay?.backdropPath, !path.isEmpty { return true }
        return collectionBackdropFallback(width: 800).url != nil
    }

    /// 占位卡的取图目标：TMDB 的 `still_path` 优先，没有时用**剧集自己的横版图**。
    ///
    /// 兜底刻意走 `homeStillImageTarget`（首页「继续观看」那条链：剧的 Thumb → Backdrop →
    /// Primary），而不是 `episodeThumbTarget` 那条「剧照 → 主图 → 占位」：后者对**真实分集**
    /// 是刻意的（拿父级图会像串了集），但占位卡本来就没有自己的图，用剧的横版图把格子填上
    /// 比一块灰底有用得多——这也是用户口径（「用他们自己的图片填坑，例如继续观看这里的图片」）。
    /// TMDB 的图免鉴权，所以 TMDB 分支不带服务端凭证；兜底分支要走服务端，凭证由它自己带。
    func placeholderThumbTarget(for placeholder: EpisodePlaceholder, width: Int)
        -> (url: URL?, authHeader: String?) {
        if let url = TMDbImageSize.url(path: placeholder.stillPath, requestedWidth: width, endpoints: tmdbEndpoints) {
            return (url, nil)
        }
        return shown.homeStillImageTarget(app?.server, width: width)
    }

    init(
        item: MediaItem,
        heroOrientation: DetailHeroOrientation = .landscape,
        backdropArtwork: DetailBackdropArtwork = DetailBackdropArtwork()
    ) {
        self.item = item
        self.heroOrientation = heroOrientation
        self.backdropArtwork = backdropArtwork
    }

    func attach(_ app: AppModel) {
        detailReloadTask?.cancel()
        detailReloadTask = nil
        movieChaptersTask?.cancel()
        movieChaptersTask = nil
        seasonOverlayTask?.cancel()
        seasonOverlayTask = nil
        seasonOverlayTaskKey = nil
        completedSeasonOverlayKey = nil
        detailReloadAttemptCount = 0
        isPageActive = true
        self.app = app
        attachedSessionGeneration = app.sessionGeneration
        tmdbEndpoints = TMDbEndpointSettings().endpoints
        rebuildDisplaySeasons()
        let target = app.currentAmbienceTarget
        backdropArtwork.captureEntry(target: .init(url: target.url, authHeader: target.authHeader, cacheScope: app.activeImageCacheScope))
    }

    func pageDidDisappear() {
        isPageActive = false
        detailReloadTask?.cancel()
        detailReloadTask = nil
        movieChaptersTask?.cancel()
        movieChaptersTask = nil
        seasonOverlayTask?.cancel()
        seasonOverlayTask = nil
        seasonOverlayTaskKey = nil
    }

    private func setTMDbOverlay(_ value: TMDbOverlay?) {
        guard value != tmdbOverlay else { return }
        tmdbOverlay = value
    }

    private func setTMDbSeasonOverlay(_ value: TMDbOverlay?) {
        guard value != tmdbSeasonOverlay else { return }
        tmdbSeasonOverlay = value
    }

    // MARK: - 选中

    /// 季选择器点选。
    ///
    /// 顺带把**按季**的两份数据清掉：季叠加层与 Bangumi 兜底候选都只对某一季成立。
    /// 不清的话，新季落地那一帧会拿旧季的候选去配新季号，闪出一批错号的占位卡。
    /// 清掉后轨道退回「只有本地集」（与换季前的观感一致），直到新季数据到位。
    func selectSeason(_ seasonID: String) {
        guard seasonID != selectedSeasonID else { return }
        selectedSeasonID = seasonID
        seasonOverlayTask?.cancel()
        seasonOverlayTask = nil
        seasonOverlayTaskKey = nil
        completedSeasonOverlayKey = nil
        setTMDbSeasonOverlay(nil)
        bangumiCandidates = []
        // 换季 = 新一轮取数，补拉预算清零。
        episodeReloadAttemptCount = 0
    }

    /// 横向选集点选 / 点播共用：记下选中 + 滚动锚点 + 每季记忆。
    func selectEpisode(_ episode: MediaItem) {
        selectedEpisodeID = episode.id
        episodeScrollFocusID = episode.id
        if let seasonID = selectedSeasonID {
            selectedEpisodeBySeason[seasonID] = episode.id
        }
    }

    /// 选中未入库分集占位：仅在配置了 TMDB API Key 时允许点击查看。
    func selectPlaceholder(_ placeholder: EpisodePlaceholder) {
        guard canInspectUncollectedItems else { return }
        let slotID = EpisodeSlot.placeholder(placeholder).id
        selectedEpisodeID = slotID
        episodeScrollFocusID = slotID
        if let seasonID = selectedSeasonID {
            selectedEpisodeBySeason[seasonID] = slotID
        }
    }

    var selectedSeasonName: String {
        selectedSeason?.name ?? "选择季"
    }

    /// 合并本地季与 TMDB 补全的未入库季。`seasons` 保持服务端事实，视图层统一消费 `displaySeasons`。
    private func rebuildDisplaySeasons() {
        var merged = seasons
        if shown.kind == .series,
           canInspectUncollectedItems,
           app?.tmdb.showPlaceholders ?? true,
           let overlay = tmdbOverlay,
           !overlay.seasons.isEmpty {
            let localNumbers = Set(seasons.compactMap(\.seasonNumber))
            var added = Set<Int>()
            for summary in overlay.seasons
            where summary.seasonNumber > 0
                && !localNumbers.contains(summary.seasonNumber)
                && (summary.episodeCount ?? 1) > 0
                && added.insert(summary.seasonNumber).inserted {
                merged.append(.tmdbUncollectedSeason(from: summary, seriesID: shown.id))
            }
            if !added.isEmpty {
                merged.sort { lhs, rhs in
                    let ln = lhs.seasonNumber ?? Int.max
                    let rn = rhs.seasonNumber ?? Int.max
                    if ln != rn { return ln < rn }
                    return lhs.id < rhs.id
                }
            }
        }
        if displaySeasons != merged {
            displaySeasons = merged
        }
    }

    // MARK: - 加载

    func load() async {
        guard let app else { return }
        tmdbEndpoints = TMDbEndpointSettings().endpoints
        completedSeasonOverlayKey = nil
        if let tmdbID = item.uncollectedTMDBMovieID {
            await loadUncollectedTMDBMovie(app: app, tmdbID: tmdbID)
            return
        }
        guard app.hasActiveMediaSource else { return }
        if let sourceID = app.activeFileSourceID {
            movieChaptersTask?.cancel()
            movieChaptersTask = nil
            await loadFileLibrary(app: app, sourceID: sourceID)
            return
        }
        // 来源解析必须早于详情内容落地；后续数据变化仅补齐尚未锁定的来源。
        await resolveBackdropSource()
        // 来源解析完成后准备实际像素，内存命中时可直接提交。
        prepareBackdrop()
        startMovieChaptersLoadIfNeeded()

        // 重进页 = 新一轮访问，补拉预算清零。
        episodeReloadAttemptCount = 0
        // 兜底候选是**按季**的，且由 Bangumi 区块在出现时重新递上来。
        bangumiCandidates = []

        // stale-while-revalidate 的唯一缓存入口：仓储内存命中即渲染；磁盘来源
        // 也先渲染，但一律再走网络确认（`MediaSnapshot.isFresh` 对磁盘恒 false）。
        let cached = await app.metadata.cachedDetail(itemID: item.id)
        guard !Task.isCancelled else {
            isLoading = false
            scheduleDetailReloadAfterCancellation()
            return
        }
        if let cached {
            applyDetailContent(cached.value)
            cachedContentFetchedAt = cached.fetchedAt
            if cached.isFresh(ttl: Self.detailFreshness, now: app.metadata.currentDate()) {
                isLoading = false
                loadError = nil
                staleNotice = nil
                await loadTMDbOverlay()
                await loadSeasonOverlay()
                await awaitMovieChaptersLoad()
                return
            }
        } else {
            isLoading = true
            loadError = nil
            detail = nil
            seasons = []
            episodes = []
            episodesBySeason = [:]
            selectedEpisodeBySeason = [:]
            selectedSeasonID = nil
            selectedEpisodeID = nil
            episodeScrollFocusID = nil
            episodeLoadError = nil
            collectionMembers = []
            collectionMembersTotalCount = nil
            membersNextStartIndex = 0
            membersLoadError = nil
        }

        async let similarItems = (try? await app.metadata.similar(itemID: item.id, limit: 12)) ?? []
        var failure: (any Error)?
        do {
            let refreshed = try await app.metadata.refreshDetail(
                itemID: item.id, kindHint: item.kind)
            guard !Task.isCancelled else {
                isLoading = false
                scheduleDetailReloadAfterCancellation()
                return
            }
            guard let refreshed else {
                isLoading = false
                if detail == nil { scheduleDetailReloadAfterCancellation() }
                return
            }
            applyDetailContent(refreshed.snapshot.value)
            cachedContentFetchedAt = refreshed.snapshot.fetchedAt
            if let seasonsFailure = refreshed.failures["seasons"] {
                failure = JellyfinError(.other(seasonsFailure.message))
                if cached == nil { loadError = seasonsFailure.message }
            }
            if let episodesFailure = refreshed.failures["episodes"], cached == nil {
                episodeLoadError = episodesFailure.message
            }
            if let membersFailure = refreshed.failures["members"] {
                membersLoadError = membersFailure.message
            }
            // 仓储默认准备第一季非特别篇；应用偏好可能选另一季，晚一步补上。
            if shown.kind == .series, let selectedSeasonID,
               selectedSeasonID != refreshed.snapshot.value.episodesSeasonID,
               episodesBySeason[selectedSeasonID] == nil {
                await loadEpisodes()
            }
            prepareBackdrop()
        } catch where JellyfinError.isCancellation(error) {
            // 取消不是错误，但加载态必须收尾（否则页面永远停在骨架屏）。
            isLoading = false
            scheduleDetailReloadAfterCancellation()
            return
        } catch where MediaFailure.isNotFound(error) {
            // 条目已在服务端删除：清空旧缓存展示，给出明确提示、标记观看历史并同步首页。
            detail = nil
            seasons = []
            episodes = []
            episodesBySeason = [:]
            cachedContentFetchedAt = nil
            staleNotice = nil
            loadError = "该内容在服务器上已不存在或已被删除。"
            movieChaptersTask?.cancel()
            movieChaptersTask = nil
            chapters = []
            isLoading = false
            if let profile = app.server?.profile {
                let sourceID = ServerViewingHistory.sourceID(for: profile)
                let deletedID = item.id
                Task {
                    if (try? await AppPlaybackHistoryStore.shared.markDeleted(sourceID: sourceID, itemID: deletedID)) == true {
                        await MainActor.run {
                            NotificationCenter.default.post(name: AppPlaybackHistoryStore.changed, object: nil)
                        }
                    }
                }
            }
            Task { await app.loadHome() }
            return
        } catch let e as JellyfinError {
            failure = e
            if cached == nil { loadError = e.errorDescription }
        } catch {
            failure = error
            if cached == nil { loadError = "\(error)" }
        }
        isLoading = false
        similar = await similarItems
        if let failure, cached != nil {
            staleNotice = StaleContentNotice(
                fetchedAt: cachedContentFetchedAt,
                causedByConnectivity: (failure as? JellyfinError)?.isConnectivityFailure ?? false)
        } else {
            staleNotice = nil
        }

        await loadTMDbOverlay()
        await loadSeasonOverlay()
        await loadCollectionOverlay()
        await awaitMovieChaptersLoad()
    }

    /// 未入库 TMDB 电影详情加载：直接由 TMDB 实体补全元数据、剧照、演员与同系列电影，
    /// 不向媒体服务器或文件库发起详情 / 章节 / 媒体信息请求。
    private func loadUncollectedTMDBMovie(app: AppModel, tmdbID: Int) async {
        movieChaptersTask?.cancel()
        movieChaptersTask = nil
        chapters = []
        seasons = []
        episodes = []
        episodesBySeason = [:]
        selectedEpisodeBySeason = [:]
        selectedSeasonID = nil
        selectedEpisodeID = nil
        episodeScrollFocusID = nil
        episodeLoadError = nil
        collectionMembers = []
        collectionMembersTotalCount = nil
        similar = []
        bangumiCandidates = []
        staleNotice = nil
        loadError = nil

        let key = TMDbEntityKey.movie(tmdbID)
        let cached = await app.tmdbEntityOverlay(key: key)
        guard !Task.isCancelled else {
            isLoading = false
            return
        }
        applyUncollectedMovieOverlay(cached, tmdbID: tmdbID)
        backdropLatch.markResolved()
        lockBackdropTargetsIfNeeded()
        prepareBackdrop()

        if cached == nil {
            isLoading = true
        }
        let didFetch = await app.refreshTMDbEntity(key: key)
        guard !Task.isCancelled else {
            isLoading = false
            return
        }
        if didFetch || cached == nil {
            let refreshed = await app.tmdbEntityOverlay(key: key)
            guard !Task.isCancelled else {
                isLoading = false
                return
            }
            applyUncollectedMovieOverlay(refreshed, tmdbID: tmdbID)
            lockBackdropTargetsIfNeeded()
            prepareBackdrop()
        }
        isLoading = false
        await loadMovieCollectionIfNeeded()
    }

    private func applyUncollectedMovieOverlay(_ overlay: TMDbOverlay?, tmdbID: Int) {
        tmdbOverlay = overlay
        let title = overlay?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = overlay?.originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let overview = overlay?.overview?.trimmingCharacters(in: .whitespacesAndNewlines)
        detail = MediaItem(
            id: item.id,
            name: (title?.isEmpty == false ? title : nil) ?? item.name,
            originalTitle: (original?.isEmpty == false ? original : nil) ?? item.originalTitle,
            kind: .movie,
            overview: (overview?.isEmpty == false ? overview : nil) ?? item.overview,
            year: overlay?.year ?? item.year,
            genres: overlay?.genres.isEmpty == false ? (overlay?.genres ?? []) : item.genres,
            communityRating: overlay?.communityRating ?? item.communityRating,
            officialRating: overlay?.contentRating ?? item.officialRating,
            cast: overlay?.displayCast(serverValue: [], preferTMDb: true) ?? item.cast,
            tmdbID: String(tmdbID)
        )
    }

    /// 仓储详情 → 各展示状态。内存与磁盘两条来源合流后的唯一落点。
    private func applyDetailContent(_ content: MediaDetailContent) {
        // 观测钩子必须在**第一行**：这一刻才是「内容即将上屏」，晚于任何状态写入都会
        // 让「上屏时已解析」这条顺序断言失去判别力（见 `onApplyDetailContent`）。
        if let onApplyDetailContent { onApplyDetailContent() }
        detailReloadAttemptCount = 0
        if detail != content.item { detail = content.item }
        if seasons != content.seasons { seasons = content.seasons }
        if collectionMembers != content.collectionMembers {
            collectionMembers = content.collectionMembers
        }
        if collectionMembersTotalCount != content.collectionMembersTotalCount {
            collectionMembersTotalCount = content.collectionMembersTotalCount
        }
        membersNextStartIndex = content.collectionMembers.count
        prepareBackdrop()

        if let seasonID = content.episodesSeasonID, !content.episodes.isEmpty {
            episodesBySeason[seasonID] = content.episodes
        }
        let preferred = app?.preferredSeasonID(in: content.seasons, seriesID: content.item.id)
        if selectedSeasonID == nil || !(content.seasons.contains { $0.id == selectedSeasonID }) {
            let nextSeasonID = preferred ?? content.episodesSeasonID
            if selectedSeasonID != nextSeasonID {
                selectedSeasonID = nextSeasonID
            }
        }
        guard let seasonID = selectedSeasonID else { return }
        if let cached = episodesBySeason[seasonID] {
            if episodes != cached { episodes = cached }
            let restored = selectedEpisodeBySeason[seasonID]
                .flatMap { id in cached.contains { $0.id == id } ? id : nil }
                ?? app?.preferredEpisodeID(in: cached, seriesID: content.item.id)
            if selectedEpisodeID != restored { selectedEpisodeID = restored }
            if episodeScrollFocusID != restored { episodeScrollFocusID = restored }
        } else {
            if !episodes.isEmpty { episodes = [] }
            if selectedEpisodeID != nil { selectedEpisodeID = nil }
            if episodeScrollFocusID != nil { episodeScrollFocusID = nil }
        }
    }

    /// 「先读缓存立即渲染 → 后台补齐 → 真补到了再重读一次」：TMDB overlay 三条链共用。
    private func refreshOverlayThenReload<Overlay>(
        read: () async -> Overlay,
        refresh: () async -> Bool,
        apply: (Overlay) -> Void,
        onRefreshed: () -> Void = {}
    ) async {
        apply(await read())
        guard !Task.isCancelled else { return }
        let didFetch = await refresh()
        guard didFetch, !Task.isCancelled else { return }
        apply(await read())
        guard !Task.isCancelled else { return }
        onRefreshed()
    }

    /// 合集的 TMDB 数据：先读已有（立即渲染），再后台补，补到后重读一次。
    func loadCollectionOverlay() async {
        guard let app, shown.kind == .boxSet else { return }
        await refreshOverlayThenReload(
            read: { await app.tmdbOverlay(for: self.shown) },
            refresh: {
                await app.refreshTMDbCollection(for: self.shown, members: self.collectionMembers).didFetch
            },
            apply: { overlay in
                tmdbOverlay = overlay
                app.noteCollectionArtwork(itemID: shown.id, posterPath: overlay?.posterPath)
            },
            onRefreshed: { prepareBackdrop() }
        )
    }

    // MARK: - 章节（电影详情页第二页）

    /// 启动章节拉取（仅电影）。已经在 await 的章节请求不跟随详情页 `.task` 的取消，
    /// 由 `pageDidDisappear` / 下一轮 `load()` 显式取消。
    private func startMovieChaptersLoadIfNeeded() {
        movieChaptersTask?.cancel()
        movieChaptersTask = nil
        guard shown.kind == .movie else {
            chapters = []
            return
        }
        movieChaptersTask = Task { [weak self] in
            await self?.loadMovieChaptersIfNeeded()
        }
    }

    /// 让 `load()` 等到本轮章节请求落地，测试与调用方拿到确定的结果；
    /// 任务本身是非结构化的，页面 task 被取消时它仍会继续，下一轮 `load()` 会替换它。
    private func awaitMovieChaptersLoad() async {
        let task = movieChaptersTask
        await task?.value
    }

    /// 读当前电影的章节。**只对电影发请求**；章节为空（文件里没有章节）时
    /// `chapters` 保持空数组，视图整栏不渲染。文件媒体库没有服务端章节接口，
    /// 与播放器同一条口径：静默跳过，不显示。
    ///
    /// 失败不弹错误：章节是详情页的增强信息，拉不到就按「没有章节」处理，
    /// 不打断详情页其它区块（与播放器的章节拉取静默回退一致）。
    func loadMovieChaptersIfNeeded() async {
        guard let app, shown.kind == .movie, app.activeFileSourceID == nil,
              let server = app.server else {
            chapters = []
            return
        }
        let itemID = shown.id
        let generation = app.sessionGeneration
        let sourceID = app.activeFileSourceID
        do {
            let raw = try await server.chapters(itemID: itemID)
            guard !Task.isCancelled, shown.id == itemID, shown.kind == .movie,
                  app.sessionGeneration == generation,
                  app.activeFileSourceID == sourceID else { return }
            chapters = Self.detailChapters(from: raw)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, shown.id == itemID, shown.kind == .movie,
                  app.sessionGeneration == generation,
                  app.activeFileSourceID == sourceID else { return }
            chapters = []
        }
    }

    static func detailChapters(from raw: [JellyfinChapter]) -> [DetailChapter] {
        raw.enumerated().map { index, chapter in
            DetailChapter(
                id: index,
                name: chapter.name,
                startSeconds: chapter.startSeconds,
                endSeconds: index + 1 < raw.count ? raw[index + 1].startSeconds : nil,
                imageTag: chapter.imageTag
            )
        }
    }

    /// 章节缩略图目标：服务端按章节抽过图（有 `imageTag` 且后端支持该路由）时
    /// 用章节图；否则退回条目自己的横版图（TMDB 优先 / 服务端图），至少不拿
    /// 一个 404 地址去换破图。
    func chapterThumbTarget(
        for chapter: DetailChapter, width: Int
    ) -> (url: URL?, authHeader: String?) {
        guard let server = app?.server else { return (nil, nil) }
        if let imageTag = chapter.imageTag, !imageTag.isEmpty,
           let url = server.chapterImageURL(
               itemID: shown.id, index: chapter.id, maxWidth: width, tag: imageTag) {
            return (url, server.authorizationHeader)
        }
        return backdropTarget(width: width)
    }

    // MARK: - 同系列电影（电影所属 TMDB 合集 → 本地条目 / 未入库占位）

    /// 读电影所属的 TMDB 合集（缓存优先、后台补齐）并把 parts 映射成轨道项。
    ///
    /// 触发点在电影自己的 overlay 落地之后（见 `loadTMDbOverlay` / 文件库详情加载）：
    /// 那时 `collectionID` 才是确定的。没有合集 / 不是电影 / 还没拿到 overlay 时
    /// 清空轨道，退回单片「正片」卡。
    private func loadMovieCollectionIfNeeded() async {
        guard let app, shown.kind == .movie, let collectionID = tmdbOverlay?.collectionID else {
            movieCollectionEntries = []
            movieCollectionTitle = nil
            return
        }
        guard !Task.isCancelled else { return }

        if let cached = await app.tmdbCollectionOverlay(id: collectionID) {
            guard !Task.isCancelled else { return }
            await applyMovieCollectionOverlay(cached)
        } else {
            movieCollectionEntries = []
            movieCollectionTitle = nil
        }
        guard !Task.isCancelled else { return }
        let didFetch = await app.refreshTMDbCollection(id: collectionID)
        guard didFetch, !Task.isCancelled else { return }
        if let fresh = await app.tmdbCollectionOverlay(id: collectionID) {
            await applyMovieCollectionOverlay(fresh)
        }
    }

    private func applyMovieCollectionOverlay(_ overlay: TMDbOverlay) async {
        movieCollectionTitle = overlay.title
        let parts = overlay.collectionParts
        guard !parts.isEmpty else {
            movieCollectionEntries = []
            return
        }
        movieCollectionEntries = await resolveMovieCollectionEntries(parts)
    }

    /// parts →（按上映日期排序）轨道项。逐条解析并去重；找不到本地条目的 part
    /// 仍保留为「未入库」占位（`item == nil`），由 TMDB 数据补全展示。
    private func resolveMovieCollectionEntries(
        _ parts: [TMDbCollectionPart]
    ) async -> [MovieCollectionEntry] {
        guard let app else { return [] }
        // 合集 parts 的接口顺序不保证是上映顺序；按 `release_date` 升序排，
        // 日期缺失的排最后，日期相同用 id 兜底保证稳定。
        let ordered = parts.sorted { lhs, rhs in
            switch (lhs.releaseDate, rhs.releaseDate) {
            case let (left?, right?) where left != right: return left < right
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.id < rhs.id
            }
        }
        var entries: [MovieCollectionEntry] = []
        var seenParts = Set<Int>()
        for part in ordered {
            guard !Task.isCancelled else { return [] }
            guard seenParts.insert(part.id).inserted else { continue }
            let item = await localMovie(for: part, app: app)
            entries.append(MovieCollectionEntry(part: part, item: item))
        }
        return entries
    }

    /// 一个 TMDB 合集 part 在本地片库中的电影。当前条目（仅限已入库条目）直接返回 `shown`。
    private func localMovie(for part: TMDbCollectionPart, app: AppModel) async -> MediaItem? {
        if !isUncollectedItem, tmdbOverlay?.entityKey == .movie(part.id) { return shown }
        if app.activeFileSourceID != nil {
            return await localFileLibraryMovie(for: part, app: app)
        }
        return await localServerMovie(for: part, app: app)
    }

    /// 服务端来源：先用 `tmdb_link` 反查（`movie/{id}` → item id），再读仓储缓存 /
    /// 刷新单条。最后才用标题搜片库，按 `tmdbID` 精确确认。
    ///
    /// 后一条兜底只会在「片库批量补全尚未跑过、对应关系还没建立」时走到：
    /// 没有它，刚配好 key 的用户第一次打开合集里的一部电影，同系列里明明在库的
    /// 电影也会被误显示为「未入库」占位、点不进去。
    /// 搜到的结果**必须** `tmdbID == part.id`；名字相同不算，避免同名重拍片串进来。
    private func localServerMovie(
        for part: TMDbCollectionPart, app: AppModel
    ) async -> MediaItem? {
        let linkedIDs = await app.tmdbLinkedItemIDs(for: .movie(part.id))
        guard !Task.isCancelled else { return nil }
        for id in linkedIDs {
            guard !Task.isCancelled else { return nil }
            if id == shown.id { return shown }
            if let cached = await app.metadata.cachedItem(itemID: id),
               cached.value.kind == .movie {
                return cached.value
            }
            if let refreshed = try? await app.metadata.refreshItem(itemID: id),
               refreshed.kind == .movie {
                return refreshed
            }
        }
        return await searchServerMovie(for: part, app: app)
    }

    private func searchServerMovie(
        for part: TMDbCollectionPart, app: AppModel
    ) async -> MediaItem? {
        guard let server = app.server else { return nil }
        let target = String(part.id)
        var terms: [String] = []
        for candidate in [part.title, part.originalTitle] {
            guard let term = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !term.isEmpty, !terms.contains(term) else { continue }
            terms.append(term)
        }
        for term in terms {
            guard let page = try? await server.itemsPage(
                parentID: nil, kinds: [.movie], recursive: true,
                startIndex: 0, limit: 12, sort: nil, watchState: nil, searchTerm: term
            ) else { continue }
            guard !Task.isCancelled else { return nil }
            if let match = page.items.first(where: { $0.kind == .movie && $0.tmdbID == target }) {
                return match
            }
        }
        return nil
    }

    /// 文件媒体库来源：在 `Library.sqlite` 的电影库里按 TMDB 标题搜（查询本身会
    /// 同时匹配条目名与 TMDB 元数据标题），再用条目的 `tmdbID` 精确确认。
    private func localFileLibraryMovie(
        for part: TMDbCollectionPart, app: AppModel
    ) async -> MediaItem? {
        guard let sourceID = app.activeFileSourceID else { return nil }
        let target = String(part.id)
        var terms: [String] = []
        for candidate in [part.title, part.originalTitle] {
            guard let term = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !term.isEmpty, !terms.contains(term) else { continue }
            terms.append(term)
        }
        for term in terms {
            guard let page = try? await app.fileLibrary.page(.init(
                sourceId: sourceID, type: .movies, search: term, limit: 20
            )) else { continue }
            guard !Task.isCancelled else { return nil }
            for raw in page.items {
                let item = FileLibraryProjection.mediaItem(raw)
                if item.kind == .movie, item.tmdbID == target { return item }
            }
        }
        return nil
    }

    /// 合集成员：仓储恢复累计页，翻页只请求新窗口。
    func loadMembers(reset: Bool) async {
        guard let app, shown.kind == .boxSet else { return }
        if reset {
            isLoadingMembers = true
            membersLoadError = nil
        }
        defer { isLoadingMembers = false }

        if reset {
            // 详情刷新已经带回首屏成员：内存快照在新鲜度内直接复用；过期或磁盘来源
            // 先上屏再走网络确认，避免同一会话久挂后合集增删条目残留。
            if let cached = await app.metadata.cachedCollectionMembers(itemID: shown.id) {
                applyMembersPage(cached.value)
                membersLoadError = nil
                if cached.isFresh(ttl: Self.detailFreshness, now: app.metadata.currentDate()) {
                    return
                }
            }
        }
        let startIndex = reset ? 0 : membersNextStartIndex
        do {
            let page = try await app.metadata.refreshCollectionMembers(
                itemID: shown.id, startIndex: startIndex)
            guard !Task.isCancelled else { return }
            if let page {
                applyMembersPage(page.value)
            }
            membersLoadError = nil
        } catch where JellyfinError.isCancellation(error) {
            return
        } catch let e as JellyfinError {
            membersLoadError = e.errorDescription
        } catch {
            membersLoadError = "\(error)"
        }
    }

    private func applyMembersPage(_ page: MediaPageContent) {
        collectionMembers = page.items
        collectionMembersTotalCount = page.totalCount
        membersNextStartIndex = page.nextStartIndex
        membersLastPageWasFull = page.lastPageWasFull
        prepareBackdrop()
    }

    /// 还有没拉完的成员：优先服务端总数；没有总数时按上一页是否满页判断。
    var hasMoreMembers: Bool {
        guard shown.kind == .boxSet else { return false }
        if let total = collectionMembersTotalCount {
            return collectionMembers.count < total
        }
        return membersLastPageWasFull
    }

    /// 读已有 TMDB 数据并触发后台补齐。失败/未配置一律静默。
    private func loadTMDbOverlay() async {
        guard let app else { return }
        await refreshOverlayThenReload(
            read: { await app.tmdbOverlay(for: self.shown) },
            refresh: { await app.refreshTMDb(for: self.shown) },
            apply: { self.setTMDbOverlay($0) },
            onRefreshed: { prepareBackdrop() }
        )
        await loadMovieCollectionIfNeeded()
    }

    /// 单次加载后提交像素。来源锁定与像素就绪是两个阶段，不把 URL 当作图片已显示。
    private func prepareBackdrop() {
        let target = heroArtworkTarget(width: DetailAmbienceImage.artURLWidth)
        backdropArtwork.prepare(target: target)
    }

    /// 文件媒体库详情加载：全部从 `Library.sqlite` 永久索引与元数据快照投影，不进入 `Media.sqlite`。
    private func loadFileLibrary(app: AppModel, sourceID: String) async {
        episodeReloadAttemptCount = 0
        bangumiCandidates = []
        chapters = []
        isLoading = detail == nil
        loadError = nil
        episodeLoadError = nil
        staleNotice = nil

        let generation = app.sessionGeneration
        do {
            let fetched = try await app.fileLibrary.detail(sourceID: sourceID, itemID: item.id)
            guard !Task.isCancelled, app.fileLibrarySessionIsCurrent(generation, sourceID: sourceID) else { return }
            fileLibraryItem = fetched.item
            let projected = FileLibraryProjection.mediaItem(fetched.item, progressOverride: fetched.progress)
            tmdbOverlay = FileLibraryProjection.tmdbOverlay(for: fetched.item)
            backdropLatch.markResolved()
            lockBackdropTargetsIfNeeded()
            prepareBackdrop()

            var projectedSeasons: [MediaItem] = []
            var initialSeasonID: String?
            var initialEpisodes: [MediaItem] = []
            fileLibrarySeasonItems = [:]
            if projected.kind == .series {
                let seasonsPage = try await app.fileLibrary.page(.init(
                    sourceId: sourceID,
                    parentId: projected.id,
                    limit: 200
                ))
                guard !Task.isCancelled, app.fileLibrarySessionIsCurrent(generation, sourceID: sourceID) else { return }
                let orderedSeasons = seasonsPage.items.sorted { lhs, rhs in
                    let ln = lhs.seasonNumber ?? Int.max
                    let rn = rhs.seasonNumber ?? Int.max
                    if ln != rn { return ln < rn }
                    return lhs.itemId < rhs.itemId
                }
                for rawSeason in orderedSeasons {
                    fileLibrarySeasonItems[rawSeason.itemId] = rawSeason
                }
                projectedSeasons = orderedSeasons.map { FileLibraryProjection.mediaItem($0) }
                initialSeasonID = app.preferredSeasonID(in: projectedSeasons, seriesID: projected.id)
                    ?? projectedSeasons.first?.id
                if let seasonID = initialSeasonID {
                    let episodes = try await app.fileLibrary.allPages(.init(
                        sourceId: sourceID,
                        parentId: seasonID,
                        limit: 500
                    ))
                    guard !Task.isCancelled, app.fileLibrarySessionIsCurrent(generation, sourceID: sourceID) else { return }
                    initialEpisodes = episodes.map { FileLibraryProjection.mediaItem($0) }
                }
            }

            let content = MediaDetailContent(
                item: projected,
                seasons: projectedSeasons,
                episodesSeasonID: initialSeasonID,
                episodes: initialEpisodes,
                collectionMembers: [],
                collectionMembersTotalCount: nil
            )
            applyDetailContent(content)
            prepareBackdrop()
            similar = []
            await loadSeasonOverlay()
            await loadMovieCollectionIfNeeded()
        } catch is CancellationError {
            isLoading = false
            return
        } catch {
            if !Task.isCancelled, app.fileLibrarySessionIsCurrent(generation, sourceID: sourceID) {
                loadError = error.localizedDescription
            }
        }
        isLoading = false
    }

    /// 读当前选中季的 TMDB 数据（先读缓存立即渲染，再后台补）。
    ///
    /// 单独一个方法而不是塞进 `loadEpisodes()`：后者在「这一季已拉过」时会提前 return，
    /// 而季的 TMDB 数据那时同样需要——两件事的缓存粒度不同（集列表 vs 季元数据）。
    ///
    /// 内部按 `(selectedSeasonID, seasonNumber, entityKey, fileSourceID, configured)` 做单飞合并：
    /// `DetailViewModel.load()` 与视图 `.task(id: selectedSeasonID)` 并发调用同一季时共享一次读库与解码。
    /// 失败/未配置一律静默：TMDB 是可选增强，任何问题都不该影响剧集页。
    func loadSeasonOverlay() async {
        guard let app, shown.kind == .series else {
            setTMDbSeasonOverlay(nil)
            return
        }
        let seasonID = selectedSeasonID
        let seasonNumber = selectedSeason?.seasonNumber
        let entityKey = tmdbOverlay?.entityKey.storageKey ?? ""
        let requestKey = "\(seasonID ?? "-")|\(seasonNumber.map(String.init) ?? "-")|\(entityKey)|\(app.activeFileSourceID ?? "")|\(app.tmdb.isConfigured)|\(app.tmdb.language)"

        if completedSeasonOverlayKey == requestKey {
            return
        }
        if seasonOverlayTaskKey == requestKey, let existing = seasonOverlayTask {
            await existing.value
            return
        }

        seasonOverlayTask?.cancel()
        seasonOverlayTaskKey = requestKey
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performSeasonOverlayLoad(app: app, expectedKey: requestKey)
        }
        seasonOverlayTask = task
        await task.value
    }

    private func performSeasonOverlayLoad(app: AppModel, expectedKey: String) async {
        defer {
            if seasonOverlayTaskKey == expectedKey {
                seasonOverlayTaskKey = nil
                seasonOverlayTask = nil
            }
        }
        if app.activeFileSourceID != nil {
            if let seasonID = selectedSeasonID,
               let rawSeason = fileLibrarySeasonItems[seasonID] {
                setTMDbSeasonOverlay(FileLibraryProjection.tmdbOverlay(
                    for: rawSeason,
                    seriesTMDbID: shown.tmdbID.flatMap(Int.init)
                ))
                completedSeasonOverlayKey = expectedKey
                return
            }
            guard let number = selectedSeason?.seasonNumber,
                  let tvID = shown.tmdbID.flatMap(Int.init),
                  app.tmdb.isConfigured
            else {
                setTMDbSeasonOverlay(nil)
                return
            }
            await refreshOverlayThenReload(
                read: { await app.tmdbSeasonOverlay(tvID: tvID, seasonNumber: number) },
                refresh: { await app.refreshTMDbSeason(tvID: tvID, seasonNumber: number) },
                apply: { self.setTMDbSeasonOverlay($0) }
            )
            if !Task.isCancelled { completedSeasonOverlayKey = expectedKey }
            return
        }
        guard let number = selectedSeason?.seasonNumber else {
            setTMDbSeasonOverlay(nil)
            return
        }
        if let seriesLink = await app.tmdbSeriesLink(for: shown) {
            guard !Task.isCancelled else { return }
            await refreshOverlayThenReload(
                read: { await app.tmdbSeasonOverlay(seriesLink: seriesLink, seasonNumber: number) },
                refresh: { await app.refreshTMDbSeason(seriesLink: seriesLink, seasonNumber: number) },
                apply: { self.setTMDbSeasonOverlay($0) }
            )
            if !Task.isCancelled { completedSeasonOverlayKey = expectedKey }
            return
        }
        if case .tv(let tvID)? = tmdbOverlay?.entityKey, app.tmdb.isConfigured {
            guard !Task.isCancelled else { return }
            await refreshOverlayThenReload(
                read: { await app.tmdbSeasonOverlay(tvID: tvID, seasonNumber: number) },
                refresh: { await app.refreshTMDbSeason(tvID: tvID, seasonNumber: number) },
                apply: { self.setTMDbSeasonOverlay($0) }
            )
            if !Task.isCancelled { completedSeasonOverlayKey = expectedKey }
            return
        }
        setTMDbSeasonOverlay(nil)
    }

    func loadEpisodes() async {
        guard let app, shown.kind == .series, let seasonID = selectedSeasonID else {
            episodes = []
            selectedEpisodeID = nil
            episodeScrollFocusID = nil
            isLoadingEpisodes = false
            episodeLoadError = nil
            return
        }
        // 未入库季来自 TMDB 补全：不请求媒体服务器，由 `loadSeasonOverlay()` 填充占位分集。
        if selectedSeason?.uncollectedTMDBSeasonNumber != nil {
            episodes = []
            selectedEpisodeID = selectedEpisodeBySeason[seasonID]
            episodeScrollFocusID = selectedEpisodeID
            isLoadingEpisodes = false
            episodeLoadError = nil
            episodeReloadAttemptCount = 0
            return
        }
        // 这一季已经拉过：同步换上，不清空、不转圈、不发请求。
        if let cached = episodesBySeason[seasonID] {
            if episodes != cached { episodes = cached }
            let restored = selectedEpisodeBySeason[seasonID]
                .flatMap { id in cached.contains { $0.id == id } ? id : nil }
                ?? app.preferredEpisodeID(in: cached, seriesID: shown.id)
            if selectedEpisodeID != restored { selectedEpisodeID = restored }
            if episodeScrollFocusID != restored { episodeScrollFocusID = restored }
            if isLoadingEpisodes { isLoadingEpisodes = false }
            if episodeLoadError != nil { episodeLoadError = nil }
            episodeReloadAttemptCount = 0
            return
        }
        if let sourceID = app.activeFileSourceID {
            isLoadingEpisodes = true
            episodeLoadError = nil
            defer {
                if selectedSeasonID == seasonID {
                    isLoadingEpisodes = false
                }
            }
            do {
                let items = try await app.fileLibrary.allPages(.init(
                    sourceId: sourceID,
                    parentId: seasonID,
                    limit: 500
                ))
                guard !Task.isCancelled, selectedSeasonID == seasonID,
                      app.activeFileSourceID == sourceID else { return }
                let loaded = items.map { FileLibraryProjection.mediaItem($0) }
                episodesBySeason[seasonID] = loaded
                episodes = loaded
                let preferred = app.preferredEpisodeID(in: loaded, seriesID: shown.id)
                selectedEpisodeID = preferred
                episodeScrollFocusID = preferred
                episodeLoadError = nil
                episodeReloadAttemptCount = 0
            } catch is CancellationError {
                return
            } catch {
                guard selectedSeasonID == seasonID else { return }
                episodeLoadError = error.localizedDescription
            }
            return
        }
        // 磁盘 / 内存投影先上屏；磁盘来源继续走网络确认。
        if let cached = await app.metadata.cachedEpisodes(seriesID: shown.id, seasonID: seasonID) {
            episodesBySeason[seasonID] = cached.value
            episodes = cached.value
            let restored = app.preferredEpisodeID(in: cached.value, seriesID: shown.id)
            selectedEpisodeID = restored
            episodeScrollFocusID = restored
            if cached.isFresh(ttl: Self.detailFreshness, now: app.metadata.currentDate()) {
                isLoadingEpisodes = false
                episodeLoadError = nil
                episodeReloadAttemptCount = 0
                return
            }
        } else {
            episodes = []
            selectedEpisodeID = nil
            episodeScrollFocusID = nil
        }
        isLoadingEpisodes = true
        episodeLoadError = nil
        defer {
            if selectedSeasonID == seasonID {
                isLoadingEpisodes = false
            }
        }
        do {
            guard let loaded = try await app.metadata.refreshEpisodes(
                seriesID: shown.id, seasonID: seasonID) else { return }
            guard !Task.isCancelled, selectedSeasonID == seasonID else { return }
            episodesBySeason[seasonID] = loaded
            episodes = loaded
            let preferred = app.preferredEpisodeID(in: loaded, seriesID: shown.id)
            selectedEpisodeID = preferred
            episodeScrollFocusID = preferred
            episodeLoadError = nil
            episodeReloadAttemptCount = 0
        } catch let e as JellyfinError {
            guard selectedSeasonID == seasonID else { return }
            episodeLoadError = e.errorDescription
        } catch where JellyfinError.isCancellation(error) {
            scheduleEpisodeReloadAfterCancellation(seasonID: seasonID)
        } catch {
            guard selectedSeasonID == seasonID else { return }
            episodeLoadError = "\(error)"
        }
    }

    /// 取消后的静默补拉：`.task` 被页面层取消后不会重启（macOS 26 实测，详情见
    /// 视图侧 `.task(id: selectedSeasonID)` 的注释），不补拉的话集列表那次访问
    /// 就永远空着。三道守卫——季没换、数据没到、没超上限；晚到的补拉也无害：
    /// `loadEpisodes` 读的是**当时**的选中季，已拉到则走缓存空转。
    private func scheduleEpisodeReloadAfterCancellation(seasonID: String) {
        guard selectedSeasonID == seasonID,
              episodesBySeason[seasonID] == nil,
              episodeReloadAttemptCount < 2 else { return }
        episodeReloadAttemptCount += 1
        episodeReloadTask?.cancel()
        episodeReloadTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await loadEpisodes()
        }
    }

    /// 首次详情请求被页面任务取消时，页面可能仍留在栈顶但已没有任务负责加载。
    /// 延迟补拉可与仓储中的单飞请求合流；真离页会由 `DetailView.onDisappear` 取消。
    private func scheduleDetailReloadAfterCancellation() {
        guard detail == nil,
              detailReloadAttemptCount < 2,
              let app,
              attachedSessionGeneration == app.sessionGeneration,
              isPageActive,
              app.hasActiveMediaSource else { return }
        detailReloadAttemptCount += 1
        detailReloadTask?.cancel()
        detailReloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled,
                  let self,
                  let app = self.app,
                  self.attachedSessionGeneration == app.sessionGeneration,
                  self.isPageActive,
                  app.hasActiveMediaSource,
                  self.detail == nil else { return }
            await self.load()
        }
    }

    // MARK: - 占位（库里没有的集）

    /// 接收 Bangumi 章节兜底候选。
    ///
    /// 由 `BangumiChapterSection` 在读到本地章节后递上来（见那里的注释：区块今天已经在
    /// 读全量章节，复用它就不必在 VM 里再读一次库、也不必复刻 `bangumiEnabled` /
    /// 登录态 / 建库就绪三道闸门）。相同内容重复递上来时直接返回，避免白白触发一次
    /// 观察失效（区块在缓存与远端两条路径上都会递一次）。
    func acceptBangumiCandidates(_ candidates: [EpisodeCandidate]) {
        guard candidates != bangumiCandidates else { return }
        bangumiCandidates = candidates
    }

    /// 重算选集轨道与其分区。
    ///
    /// 三个输入各自 `didSet` 调用（本地集、季叠加层、兜底候选），所以「TMDB 数据晚到」
    /// 「切季」「播放后刷新」都不需要各自记得再算一次——少一处调用点就少一处漏算。
    /// 分区与轨道收在**同一个出口**重算：视图拿分区去切 `episodeSlots`，两者分开写
    /// 迟早会漂，漂一格就是「点了 31-60 却看到 1-30」。
    private func rebuildEpisodeSlots() {
        let slots: [EpisodeSlot]
        if app?.tmdb.showPlaceholders ?? true {
            slots = EpisodeSlotBuilder.build(
                seasonNumber: selectedSeason?.seasonNumber,
                local: episodes,
                primary: tmdbSeasonOverlay?.episodeCandidates ?? [],
                fallback: bangumiCandidates,
                now: Date())
        } else {
            // 关掉开关 = 退回加占位之前的行为（`episodes` 就是全部）。
            slots = episodes.map(EpisodeSlot.local)
        }
        let chunks = EpisodeChunker.chunk(slots)
        if episodeSlots != slots {
            episodeSlots = slots
        }
        if episodeChunks != chunks {
            episodeChunks = chunks
        }
        // 未入库季没有本地分集：TMDB 季数据到达后自动选中首个占位分集，方便直接查看简介与操作。
        if selectedSeason?.uncollectedTMDBSeasonNumber != nil,
           canInspectUncollectedItems,
           !slots.isEmpty {
            let currentValid = selectedEpisodeID.map { id in slots.contains { $0.id == id } } ?? false
            if !currentValid {
                let remembered = selectedSeasonID
                    .flatMap { selectedEpisodeBySeason[$0] }
                    .flatMap { id in slots.contains { $0.id == id } ? id : nil }
                let target = remembered ?? slots.first?.id
                selectedEpisodeID = target
                episodeScrollFocusID = target
            }
        }
    }

    /// 文件媒体库手动匹配 / 解除匹配或刮削完成后的刷新：允许新背景图生效。
    func reloadForMetadataChange() async {
        guard let app, app.activeFileSourceID != nil, !isUncollectedItem else { return }
        lockedBackdropTargets = [:]
        lockedPortraitHeroTargets = [:]
        episodesBySeason = [:]
        await load()
    }

    /// 播放退出/结束回传落库后静默刷新详情与选集（不重置骨架屏、不打断页面浏览）。
    func reloadAfterPlayback() async {
        guard let app, !isUncollectedItem else { return }
        if let sourceID = app.activeFileSourceID {
            let generation = app.sessionGeneration
            if let fetched = try? await app.fileLibrary.detail(sourceID: sourceID, itemID: item.id) {
                guard !Task.isCancelled, app.fileLibrarySessionIsCurrent(generation, sourceID: sourceID) else { return }
                fileLibraryItem = fetched.item
                detail = FileLibraryProjection.mediaItem(fetched.item, progressOverride: fetched.progress)
                tmdbOverlay = FileLibraryProjection.tmdbOverlay(for: fetched.item)
            }
            if shown.kind == .series, let seasonID = selectedSeasonID,
               let items = try? await app.fileLibrary.allPages(.init(sourceId: sourceID, parentId: seasonID, limit: 500)) {
                guard !Task.isCancelled,
                      app.fileLibrarySessionIsCurrent(generation, sourceID: sourceID),
                      selectedSeasonID == seasonID else { return }
                let loaded = items.map { FileLibraryProjection.mediaItem($0) }
                // 清空其他季的旧缓存，避免跨季连播后切回别的季仍展示旧进度。
                episodesBySeason = [seasonID: loaded]
                episodes = loaded
                if let currentID = selectedEpisodeID,
                   loaded.contains(where: { $0.id == currentID }) {
                } else {
                    let preferred = app.preferredEpisodeID(in: loaded, seriesID: shown.id)
                    selectedEpisodeID = preferred
                    episodeScrollFocusID = preferred
                }
            }
            return
        }
        if let loaded = try? await app.metadata.refreshItem(itemID: item.id) {
            detail = loaded
        }
        if shown.kind == .series, let seasonID = selectedSeasonID {
            if let loaded = try? await app.metadata.refreshEpisodes(
                seriesID: shown.id, seasonID: seasonID) {
                episodesBySeason[seasonID] = loaded
                episodes = loaded
                if let currentID = selectedEpisodeID,
                   loaded.contains(where: { $0.id == currentID }) {
                    // 保持选中集，其 playState 已由仓储写回最新值。
                } else {
                    let preferred = app.preferredEpisodeID(in: loaded, seriesID: shown.id)
                    selectedEpisodeID = preferred
                    episodeScrollFocusID = preferred
                }
            }
        }
    }

    /// 已看状态写回：先更新仓储（内存全部投影 + SQLite），再同步本页展示值。
    func applyPlayState(_ state: MediaItem.PlayState, toItemID id: MediaItem.ID, persistToRepository: Bool = true) async {
        let generation = attachedSessionGeneration
        if let app {
            guard generation == app.sessionGeneration else { return }
            if persistToRepository {
                let repository = await app.metadata.currentRepository()
                guard generation == app.sessionGeneration, generation == attachedSessionGeneration else { return }
                await repository?.applyPlayState(state, forItemID: id, persistToStore: true)
            }
            guard generation == app.sessionGeneration, generation == attachedSessionGeneration else { return }
        }
        if var current = detail, current.id == id {
            current.playState = state
            detail = current
        }
        if let index = episodes.firstIndex(where: { $0.id == id }) {
            episodes[index].playState = state
        }
        for (seasonID, cached) in episodesBySeason {
            guard let index = cached.firstIndex(where: { $0.id == id }) else { continue }
            episodesBySeason[seasonID]?[index].playState = state
        }
    }

}
