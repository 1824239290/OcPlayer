import CoreModel
import Foundation
import JellyfinKit
import MetadataKit
@testable import OcPlayer
@testable import PlaybackKit
import XCTest

/// 使用生产默认 Stopped 超时与真实首页/SQLite 路径，防止末次进度被旧响应覆盖。
@MainActor
final class StoppedProgressRegressionTests: XCTestCase {
    func testNormalStoppedRefreshKeepsFinalProgress() async throws {
        try await verifyProgress(suspendStopped: false)
    }

    func testTimedOutStoppedRefreshKeepsFinalProgress() async throws {
        try await verifyProgress(suspendStopped: true)
    }

    func testCompletedStoppedRefreshRemovesContinueWatchingWithoutManualRefresh() async throws {
        try await verifyProgress(suspendStopped: false, position: 100)
    }

    func testCompletedStoppedTimeoutDoesNotRestoreContinueWatching() async throws {
        try await verifyProgress(suspendStopped: true, position: 100)
    }

    func testNaturalEpisodeEndAutomaticallyDismissesAndRefreshesHome() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppModel()
        app.metadata.setup(directory: directory)
        _ = await app.metadata.waitUntilReady()
        let episode = MediaItem(id: "natural-end", name: "Episode", kind: .episode,
                                playState: .init(played: false, percentage: 0.42, positionSeconds: 42))
        let server = StubMediaServer()
        server.resumeResult = .success([episode])
        app.server = server
        await app.loadHome()
        let controller = PlaybackController()
        app.playback = controller
        controller.state.apply(.durationChanged(.seconds(100)))
        controller.state.apply(.positionChanged(.seconds(99)))
        let source = StoppedProgressSource(position: 99, state: .stopped)
        defer { _ = source; _ = controller }
        app.playbackReporting = PlaybackReportingCoordinator(stateSource: source, heartbeatInterval: .milliseconds(5))
        let request = PlaybackRequest(title: episode.name, uri: "http://stub.invalid/episode",
                                      sessionContext: PlaybackSessionContext(itemID: episode.id))
        app.nowPlayingItem = episode
        app.presentedPlayer = request
        app.startReporting(item: episode, resumeSeconds: nil, request: request)
        for _ in 0..<200 where app.dismissFollowUpTask == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let refresh = try XCTUnwrap(app.dismissFollowUpTask, "自然播完应自动退出并排队刷新首页")
        await refresh.value
        XCTAssertNil(app.presentedPlayer)
        XCTAssertTrue(app.home.resume.isEmpty)
        let store = try XCTUnwrap(app.metadata.activeStore)
        let persisted = try await store.item(episode.id, tenant: TenantID(profile: server.profile))
        XCTAssertEqual(persisted?.item.playState?.positionSeconds, 99)
    }

    private func verifyProgress(suspendStopped: Bool, position: Int = 42) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppModel()
        app.metadata.setup(directory: directory)
        _ = await app.metadata.waitUntilReady()
        let old = MediaItem(id: "progress-probe", name: "probe", kind: .movie,
                            playState: .init(played: false, percentage: 0, positionSeconds: 0))
        let server = StubMediaServer()
        server.itemResult = .success(old)
        server.resumeResult = .success([old])
        app.server = server
        _ = try await app.metadata.refreshItem(itemID: old.id)
        await app.loadHome()
        let controller = PlaybackController()
        app.playback = controller
        app.nowPlayingItem = old
        controller.state.apply(.durationChanged(.seconds(100)))
        controller.state.apply(.positionChanged(.seconds(position)))
        let source = StoppedProgressSource(position: Double(position))
        let reporter = SuspendingStoppedReporter(server: server, item: old, suspend: suspendStopped)
        defer { reporter.release(); _ = source; _ = controller }
        let coordinator = PlaybackReportingCoordinator(stateSource: source, heartbeatInterval: .seconds(60))
        app.playbackReporting = coordinator
        coordinator.start(reporter: reporter, context: PlaybackSessionContext(itemID: old.id),
                          requestID: UUID(), resumeSeconds: nil, onTerminal: { _ in })
        app.dismissPlayer()
        await app.metadata.pendingPlaybackProgressWrite?.value
        let store = try XCTUnwrap(app.metadata.activeStore)
        let tenant = TenantID(profile: server.profile)
        let before = try await store.item(old.id, tenant: tenant)
        print("PROBE local-before-refresh suspend=\(suspendStopped) position=\(before?.item.playState?.positionSeconds ?? -1)")
        XCTAssertEqual(before?.item.playState?.positionSeconds, Double(position))
        await app.dismissFollowUpTask?.value
        let after = try await store.item(old.id, tenant: tenant)
        print("PROBE after-refresh suspend=\(suspendStopped) pendingStop=\(reporter.isSuspended) home=\(app.home.resume.first?.playState?.positionSeconds ?? -1) disk=\(after?.item.playState?.positionSeconds ?? -1)")
        if position == 100 {
            XCTAssertTrue(app.home.resume.isEmpty, "已看完的一集不能在退出播放器后补回继续观看")
        } else {
            XCTAssertEqual(app.home.resume.first?.playState?.positionSeconds, Double(position),
                           "服务端上报超时不应把刚写入的本地末次进度盖旧")
        }
        XCTAssertEqual(after?.item.playState?.positionSeconds, Double(position))
        XCTAssertEqual(reporter.isSuspended, suspendStopped)
    }
}

@MainActor
private final class StoppedProgressSource: PlaybackReportingStateSource {
    let position: Double
    let state: PlaybackReportSnapshot.State
    init(position: Double, state: PlaybackReportSnapshot.State = .active) {
        self.position = position
        self.state = state
    }

    func playbackReportSnapshot(for requestID: PlaybackRequest.ID) -> PlaybackReportSnapshot? {
        PlaybackReportSnapshot(state: state, positionSeconds: position, durationSeconds: 100, sourceOpenFailed: false)
    }
}

@MainActor
private final class SuspendingStoppedReporter: PlaybackReporting {
    let server: StubMediaServer
    let item: MediaItem
    let suspend: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isSuspended = false

    init(server: StubMediaServer, item: MediaItem, suspend: Bool) {
        self.server = server; self.item = item; self.suspend = suspend
    }
    func reportPlaybackStart(context: PlaybackSessionContext, positionSeconds: Double) async {}
    func reportPlaybackProgress(context: PlaybackSessionContext, positionSeconds: Double, isPaused: Bool) async {}
    func reportPlaybackStopped(context: PlaybackSessionContext, positionSeconds: Double) async {
        if suspend {
            isSuspended = true
            await withCheckedContinuation { continuation = $0 }
            isSuspended = false
        }
        var updated = item
        updated.playState = .init(played: false, percentage: positionSeconds / 100, positionSeconds: positionSeconds)
        server.resumeResult = .success([updated])
    }
    func release() { continuation?.resume(); continuation = nil }
}
