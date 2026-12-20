import Foundation

/// App 层 UserDefaults key 的单一登记处。
///
/// 背景：`@AppStorage("dev.jumusu.ocplayer.xxx")` / `UserDefaults` 的 key 是手拼
/// 字符串，同一个 key 在多个文件各写一份（`ambientBackdrop` 曾散在设置页 /
/// 详情页 / 首页氛围三处，该键已随「海报氛围背景」开关一并移除）——改一处忘
/// 两处就是静默漂移。新 key 一律加在这里。
enum SettingsKeys {
    /// 播放内核 HTTP 预读窗口（MiB；0 = 内核默认）。设置页 ↔ PlaybackPreferences ↔ 装配。
    static let httpReadAheadMiB = "dev.jumusu.ocplayer.playback.httpReadAheadMiB"
    /// 播放内核 HTTP 回退预算（MiB；0 = 内核默认 16 MiB）。设置页 ↔ PlaybackPreferences ↔ 装配。
    static let httpBackBufferMiB = "dev.jumusu.ocplayer.playback.httpBackBufferMiB"
    /// 跳过片头开关（默认开）。设置页 ↔ PlaybackPreferences ↔ PlaybackController 门控。
    static let skipIntro = "dev.jumusu.ocplayer.playback.skipIntro"
    /// 跳过片尾开关（默认开）。片尾标记与末 90 秒保底提示一并受控。
    static let skipOutro = "dev.jumusu.ocplayer.playback.skipOutro"
    /// 保底跳过片尾的保留秒数（片长 − 该值为落点；0 = 不保留，默认 10）。
    static let outroRetentionSeconds = "dev.jumusu.ocplayer.playback.outroRetentionSeconds"
    /// 默认字幕语言偏好（中文优先·简体为默认）。设置页 ↔ `PlaybackPreferences`
    /// ↔ 轨道就绪后的自动选轨（`SubtitleTrackSelector`）。
    static let subtitleLanguagePreference = "dev.jumusu.ocplayer.playback.subtitleLanguage"
    /// 画质增强（亮度上采样）档位：存 `PlaybackUpscalerMode.rawValue`，缺省 / 坏值 = 关闭。
    /// 设置页 ↔ `PlaybackPreferences` ↔ 装配点（引擎创建参数）。
    static let lumaUpscaler = "dev.jumusu.ocplayer.playback.lumaUpscaler"
    /// 字幕外观（位置 / 边距 / 颜色 / 描边 / 加粗）。缺省 = 不干预（用片源自带样式）。
    /// 见 `PlaybackPreferences.subtitleStyle`。
    static let subtitleAlignment = "dev.jumusu.ocplayer.playback.subtitleAlignment"
    static let subtitleMarginVertical = "dev.jumusu.ocplayer.playback.subtitleMarginVertical"
    static let subtitlePrimaryColor = "dev.jumusu.ocplayer.playback.subtitlePrimaryColor"
    static let subtitleOutlineColor = "dev.jumusu.ocplayer.playback.subtitleOutlineColor"
    static let subtitleOutlineWidth = "dev.jumusu.ocplayer.playback.subtitleOutlineWidth"
    static let subtitleBold = "dev.jumusu.ocplayer.playback.subtitleBold"
    /// 是否用上面这些值**替换**字幕自带样式（默认关：只填空缺，ASS 特效字体保留）。
    static let subtitleStyleOverrides = "dev.jumusu.ocplayer.playback.subtitleStyleOverrides"
    /// 详情页选集排序：true = 正序（第 1 集在前），false = 倒序（最新在前）。
    static let episodeSortAscending = "dev.jumusu.ocplayer.detail.episodeSortAscending"
    /// 首页栏目顺序与显隐：逗号分隔 token（`rawValue` = 显示，`-rawValue` = 已关闭），
    /// 全部栏目都在串里（关掉的不丢位置）；缺项 = 已关闭（旧格式迁移）。
    /// 设置页 ↔ HomeView 渲染，见 `HomeSectionLayout` / `HomeSectionPreference`。
    static let homeSections = "dev.jumusu.ocplayer.home.sections"
    /// Bangumi 进度页排序偏好。
    static let bangumiProgressSort = "dev.jumusu.ocplayer.bangumi.progressSort"
    /// Bangumi 集成启用开关（默认开）。关闭只藏 UI 与停网络活动，登录态/关联/缓存保留。
    static let bangumiEnabled = "dev.jumusu.ocplayer.bangumi.enabled"
    /// MoviePilot 集成启用开关（默认开）。关闭只藏 UI 与停网络活动，服务器配置保留。
    static let moviepilotEnabled = "dev.jumusu.ocplayer.moviepilot.enabled"
    /// 弹幕诊断日志开关。
    static let danmakuDiagnostics = "dev.jumusu.ocplayer.danmaku.diagnostics"
    /// 播放偏好（`PlaybackPreferences` 的存取口都在那一处，key 统一登记在这里）。
    static let playbackRate = "dev.jumusu.ocplayer.playback.rate"
    static let playbackVolume = "dev.jumusu.ocplayer.playback.volume"
    static let playbackMuted = "dev.jumusu.ocplayer.playback.muted"
    static let playbackSubtitleScale = "dev.jumusu.ocplayer.playback.subtitleScale"
    /// 弹幕偏好（HUD 弹幕菜单 ↔ `PlaybackPreferences` ↔ 装配点）。
    static let danmakuEnabled = "dev.jumusu.ocplayer.danmaku.enabled"
    static let danmakuOpacity = "dev.jumusu.ocplayer.danmaku.opacity"
    static let danmakuDisplayArea = "dev.jumusu.ocplayer.danmaku.displayArea"
    static let danmakuBlockTop = "dev.jumusu.ocplayer.danmaku.blockTop"
    static let danmakuBlockBottom = "dev.jumusu.ocplayer.danmaku.blockBottom"
    static let danmakuBlockScroll = "dev.jumusu.ocplayer.danmaku.blockScroll"
    /// 弹幕渲染路线（true = App 层 overlay，false = 内核渲染；默认内核）。
    static let danmakuUseOverlayRenderer = "dev.jumusu.ocplayer.danmaku.useOverlayRenderer"
    /// 「合并重复」：内核弹幕配置，仅内核渲染路线生效（overlay 不实现 merge）。
    static let danmakuMergeDuplicates = "dev.jumusu.ocplayer.danmaku.mergeDuplicates"
    static let danmakuAllowStacking = "dev.jumusu.ocplayer.danmaku.allowStacking"
    static let danmakuFontSize = "dev.jumusu.ocplayer.danmaku.fontSize"
    /// 弹幕描边粗细（0 = 无，1 = 细，2 = 标准，3 = 粗）。
    static let danmakuOutlineWidth = "dev.jumusu.ocplayer.danmaku.outlineWidth"
    /// 弹幕投影样式（0 = 无，1 = 柔和，2 = 中等，3 = 强烈）。
    static let danmakuShadowStyle = "dev.jumusu.ocplayer.danmaku.shadowStyle"
    /// 弹幕自动装载开关（`DanmakuCoordinator`，此前硬编码在协调器里）。
    static let danmakuAutoLoad = "dev.jumusu.ocplayer.danmaku.autoLoad"
    /// 诊断日志：详细（debug）档开关。关（默认）= 只落 info 及以上（状态迁移 / 失败）；
    /// 开 = 连守卫与中间态一起落盘，排障用。见 `DiagnosticsSettings`。
    static let diagnosticsVerbose = "dev.jumusu.ocplayer.diagnostics.verbose"
    // MARK: - 镜像源（设置 → 镜像源）

    /// Bangumi 镜像**开关**（默认关）。设置页在「设置 → Bangumi → 镜像源」里拨。
    ///
    /// ⚠️ 这些键由**域包直接读**（`BangumiURL.mirrorEnabledKey` /
    /// `TMDbEndpointSettings.mirrorEnabledKey`）——App 只负责写。两侧字面量必须逐字
    /// 一致，`MirrorKeyContractTests` 会逐个比对（写错一个字就是「开关拨了没反应」）。
    ///
    /// **两家各管各的**：镜像按线路配，Bangumi 与 TMDB 常常是两个不同的镜像提供方，
    /// 用同一个开关只是巧合，不是约束。
    static let bangumiMirrorEnabled = "dev.jumusu.ocplayer.bangumi.mirrorEnabled"
    /// Bangumi 镜像根域（String，空 = 官方）。读到它的地方：`BangumiURL.domains`。
    static let bangumiMirrorRootDomain = "dev.jumusu.ocplayer.bangumi.mirrorRootDomain"
    /// TMDB 镜像**开关**（默认关）。设置页在「设置 → TMDB → 镜像源」里拨。
    static let tmdbMirrorEnabled = "dev.jumusu.ocplayer.tmdb.mirrorEnabled"
    /// TMDB API 镜像根（String，空 = 官方）。读到它的地方：`TMDbEndpointSettings`。
    static let tmdbMirrorAPIBaseURL = "dev.jumusu.ocplayer.tmdb.mirrorAPIBaseURL"
    /// TMDB 图片镜像根（String，空 = 官方）。读到它的地方：`TMDbImageSize.url`。
    static let tmdbMirrorImageBaseURL = "dev.jumusu.ocplayer.tmdb.mirrorImageBaseURL"

    /// 更新检查：上一次拿到结果的时间（timeIntervalSince1970），自动检查的 24h 节流依据。
    static let updateLastCheckedAt = "dev.jumusu.ocplayer.update.lastCheckedAt"
    /// 更新检查：用户选择忽略提醒的版本号。
    /// 串里的 `OcPlayer` 大小写是历史原样——改掉等于丢用户的忽略记录。
    static let updateIgnoredVersion = "dev.jumusu.OcPlayer.ignoredVersion"
    /// 更新检查通道（stable / preview）。
    static let updateChannel = "dev.jumusu.ocplayer.update.channel"
}

extension UserDefaults {
    /// 带默认值的 bool 读取。
    ///
    /// **别用 `bool(forKey:)` 读「默认开」的开关**：`@AppStorage` / Toggle 只会把
    /// 用户拨过的值写盘，默认值从不落盘。键不存在时 `bool(forKey:)` 返回 false，
    /// 于是「默认开」的开关对从未拨过它的人（含全新安装）实际是关的——这个坑
    /// 让 Bangumi 自动标看过静默失效过一次（review-20260914 P1-2）。
    /// 本方法在键不存在时回 fallback，语义与 Toggle 的默认值一致。
    func bool(forKey key: String, default fallback: Bool) -> Bool {
        guard object(forKey: key) != nil else { return fallback }
        return bool(forKey: key)
    }
}
