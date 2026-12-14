import CoreModel
import DiagnosticsKit
import Foundation
import OcPlayerCore

/// 一台已登录的飞牛影视（fnOS TrimMedia）服务器。
///
/// 飞牛影视走私有 `/v/api/v1/...` 协议与 `authx` 签名，所有接口由共享 Rust Core
/// (`ocp-fnos` / `ocp-core`) 实现；本类型持有端点决议器、原始 token，并承担外挂字幕下载。
public final class FnOsServer: CoreTransportServer, @unchecked Sendable {
    private let storedProfile: ServerProfile
    private let accessToken: String
    private let directory: ServerEndpointDirectory
    private let sessionConfiguration: URLSessionConfiguration
    private let coreFacadeLock = NSLock()
    private var coreFacadeInitialized = false
    private var cachedCoreFacade: RustCoreMediaServer?

    private var coreFacade: RustCoreMediaServer? {
        coreFacadeLock.lock()
        defer { coreFacadeLock.unlock() }
        if !coreFacadeInitialized {
            cachedCoreFacade = RustCoreMediaServer(weakWrapping: self)
            coreFacadeInitialized = true
        }
        return cachedCoreFacade
    }

    var allowsCoreTransport: Bool {
        OcpCoreFeature.supportsNativeTransport(sessionConfiguration)
    }

    func resolveCoreEndpoint() async { _ = await directory.resolvedURL() }

    func failoverCoreEndpoint(from failed: URL) async -> Bool {
        await directory.reportFailure(of: failed)
    }

    /// 飞牛影视的图片（`/v/api/v1/sys/img/...`）与直连播放流（`/v/api/v1/media/range/...`）
    /// 直接接受裸 `Authorization: <token>` 请求头（无 `MediaBrowser` 前缀）。
    public var authorizationHeader: String { accessToken }

    public var profile: ServerProfile {
        var updated = storedProfile
        updated.baseURL = directory.currentURL
        return updated
    }

    init(
        profile: ServerProfile,
        accessToken: String,
        directory: ServerEndpointDirectory,
        sessionConfiguration: URLSessionConfiguration = .default
    ) {
        self.storedProfile = profile
        self.accessToken = accessToken
        self.directory = directory
        self.sessionConfiguration = sessionConfiguration
    }

    public static func resume(
        profile: ServerProfile,
        from store: ServerStore,
        sessionConfiguration: URLSessionConfiguration = .default
    ) -> FnOsServer? {
        guard let token = store.token(for: profile) else { return nil }
        let directory = store.endpointDirectory(for: profile, sessionConfiguration: sessionConfiguration)
        directory.setAuthorizationHeader(token)
        return FnOsServer(
            profile: profile,
            accessToken: token,
            directory: directory,
            sessionConfiguration: sessionConfiguration
        )
    }

    private func requireCore() throws -> RustCoreMediaServer {
        guard let core = coreFacade else {
            throw JellyfinError(.other("飞牛影视需要 OcPlayer Core 传输层"))
        }
        return core
    }

    // MARK: - MediaServer (all routed through RustCoreMediaServer -> ocp-fnos)

    public func userViews() async throws -> [MediaLibrary] {
        try await requireCore().userViews()
    }

    public func latestItems(limit: Int) async throws -> [MediaItem] {
        try await requireCore().latestItems(limit: limit)
    }

    public func resumeItems() async throws -> [MediaItem] {
        try await requireCore().resumeItems()
    }

    public func nextUp() async throws -> [MediaItem] {
        try await requireCore().nextUp()
    }

    public func randomBackdropItems(limit: Int) async throws -> [MediaItem] {
        try await requireCore().randomBackdropItems(limit: limit)
    }

    public func playedItemsPage(startIndex: Int, limit: Int) async throws -> ServerPlayedItemsPage {
        try await requireCore().playedItemsPage(startIndex: startIndex, limit: limit)
    }

    @discardableResult
    public func markPlayed(itemID: String) async throws -> MediaItem.PlayState {
        try await requireCore().markPlayed(itemID: itemID)
    }

    @discardableResult
    public func markUnplayed(itemID: String) async throws -> MediaItem.PlayState {
        try await requireCore().markUnplayed(itemID: itemID)
    }

    public func item(_ id: String) async throws -> MediaItem {
        try await requireCore().item(id)
    }

    public func chapters(itemID: String) async throws -> [JellyfinChapter] {
        try await requireCore().chapters(itemID: itemID)
    }

    public func itemsPage(
        parentID: String?,
        kinds: [MediaItem.Kind]?,
        recursive: Bool,
        startIndex: Int,
        limit: Int,
        sort: MediaItemsSort?,
        watchState: MediaItemsWatchState?,
        searchTerm: String?
    ) async throws -> MediaItemsPage {
        try await requireCore().itemsPage(
            parentID: parentID, kinds: kinds, recursive: recursive,
            startIndex: startIndex, limit: limit, sort: sort,
            watchState: watchState, searchTerm: searchTerm
        )
    }

    public func items(
        parentID: String?,
        kinds: [MediaItem.Kind]?,
        recursive: Bool,
        limit: Int
    ) async throws -> [MediaItem] {
        try await requireCore().items(parentID: parentID, kinds: kinds, recursive: recursive, limit: limit)
    }

    public func seasons(seriesID: String) async throws -> [MediaItem] {
        try await requireCore().seasons(seriesID: seriesID)
    }

    public func episodes(seriesID: String, seasonID: String?) async throws -> [MediaItem] {
        try await requireCore().episodes(seriesID: seriesID, seasonID: seasonID)
    }

    public func episodes(seriesID: String, startingAt startItemID: String, limit: Int) async throws -> [MediaItem] {
        try await requireCore().episodes(seriesID: seriesID, startingAt: startItemID, limit: limit)
    }

    public func similar(itemID: String, limit: Int) async throws -> [MediaItem] {
        try await requireCore().similar(itemID: itemID, limit: limit)
    }

    public func currentUserAvatarTag() async throws -> String? { nil }

    public func userImageURL(tag: String?) -> URL? { nil }

    public func imageURL(itemID: String, type: ItemImageType, maxWidth: Int?, tag: String?) throws -> URL {
        guard let url = profile.imageURL(itemID: itemID, type: type, maxWidth: maxWidth, tag: tag) else {
            throw JellyfinError(.badServerURL)
        }
        return url
    }

    public func streamURL(itemID: String, mediaSourceID: String?, playSessionID: String?) throws -> String {
        let base = MediaServerLogin.fnosAPIBaseURL(from: profile.baseURL)
        let mediaGuid = (mediaSourceID?.isEmpty == false) ? mediaSourceID! : itemID
        guard let url = ServerURLBuilder.url(base: base, path: "/api/v1/media/range/\(mediaGuid)", query: []) else {
            throw JellyfinError(.badServerURL)
        }
        return url.absoluteString
    }

    public func mediaSegments(itemID: String) async throws -> [JellyfinMediaSegment] {
        try await requireCore().mediaSegments(itemID: itemID)
    }

    public func externalSubtitles(itemID: String) async throws -> [ExternalSubtitle] {
        try await externalSubtitles(itemID: itemID, mediaSourceID: nil)
    }

    public func externalSubtitles(itemID: String, mediaSourceID: String?) async throws -> [ExternalSubtitle] {
        try await requireCore().externalSubtitles(itemID: itemID, mediaSourceID: mediaSourceID)
    }

    public func downloadSubtitle(_ subtitle: ExternalSubtitle) async throws -> URL {
        let base = MediaServerLogin.fnosAPIBaseURL(from: await directory.resolvedURL())
        let relativePath: String
        if subtitle.remotePath.hasPrefix("/v/") {
            relativePath = String(subtitle.remotePath.dropFirst(2))
        } else {
            relativePath = subtitle.remotePath
        }
        guard let target = ServerURLBuilder.url(base: base, path: relativePath, query: []) else {
            throw JellyfinError(.badServerURL)
        }
        var request = URLRequest(url: target)
        request.httpMethod = "GET"
        request.setValue(accessToken, forHTTPHeaderField: "Authorization")
        if let ua = ClientIdentity.customUserAgent {
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        let session = URLSession(configuration: sessionConfiguration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw JellyfinError.status(status)
        }
        return try subtitle.writeToCache(data, profile: profile)
    }

    public func mediaFileInfo(itemID: String) async throws -> MediaFileInfo? {
        try await requireCore().mediaFileInfo(itemID: itemID)
    }

    public func playbackInfo(itemID: String) async throws -> PlaybackInfo {
        try await requireCore().playbackInfo(itemID: itemID)
    }

    public func reportPlaybackStart(context: PlaybackSessionContext, positionSeconds: Double) async {
        await coreFacade?.reportPlaybackStart(context: context, positionSeconds: positionSeconds)
    }

    public func reportPlaybackProgress(context: PlaybackSessionContext, positionSeconds: Double, isPaused: Bool) async {
        await coreFacade?.reportPlaybackProgress(context: context, positionSeconds: positionSeconds, isPaused: isPaused)
    }

    public func reportPlaybackStopped(context: PlaybackSessionContext, positionSeconds: Double) async {
        await coreFacade?.reportPlaybackStopped(context: context, positionSeconds: positionSeconds)
    }

    public func reportPlaybackStoppedWithConfirmation(context: PlaybackSessionContext, positionSeconds: Double) async -> Bool {
        await coreFacade?.reportPlaybackStoppedWithConfirmation(context: context, positionSeconds: positionSeconds) ?? false
    }
}
