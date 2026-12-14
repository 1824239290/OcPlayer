import Foundation
import JellyfinKit
import PlaybackKit
import OcPlayerCore

// 上报协议 `PlaybackReporting` 由 JellyfinKit 提供（只有那 3 条方法）：
// 协调器只依赖它需要的契约，测试替身不必实现整个 `MediaServer`。
// 生产侧 `JellyfinServer` / `EmbyServer` 都经 `MediaServer` 满足它。

struct PlaybackReportSnapshot: Equatable {
    enum State: String, Equatable {
        case active
        case paused
        case stopped
        case error
    }

    let state: State
    let positionSeconds: Double
    let durationSeconds: Double
    let sourceOpenFailed: Bool
}

@MainActor
protocol PlaybackReportingStateSource: AnyObject {
    func playbackReportSnapshot(for requestID: PlaybackRequest.ID) -> PlaybackReportSnapshot?
}

extension PlaybackController: PlaybackReportingStateSource {}

/// Serializes Jellyfin playback lifecycle reports for one player.
///
/// The queue deliberately outlives an active session: a new Start waits for the
/// previous Stopped, and a Stopped waits for the latest Progress. This prevents
/// a slow request from moving Jellyfin's resume position backwards.
@MainActor
final class PlaybackReportingCoordinator {
    struct TerminalEvent: Equatable, Sendable {
        let requestID: PlaybackRequest.ID
        let reachedEnd: Bool
    }

    enum BackgroundReport {
        case progress(Task<Void, Never>)
        case terminal(Task<Void, Never>)

        var task: Task<Void, Never> {
            switch self {
            case .progress(let task), .terminal(let task): task
            }
        }
    }

    private struct ReportKey: Hashable, Sendable {
        let profileID: String?
        let itemID: String
    }

    private struct Session: Sendable {
        let generation: UInt64
        let reportKey: ReportKey
        let reporter: any PlaybackReporting
        let context: PlaybackSessionContext
        let requestID: PlaybackRequest.ID
        let startTask: Task<Void, Never>
        let lateLifecycleReports: LateLifecycleReports
        let onStoppedConfirmed: (@MainActor @Sendable (String) async -> Void)?
        let onTerminal: @MainActor @Sendable (TerminalEvent) -> Void
    }

    private final class ConfirmationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func set(_ confirmed: Bool) {
            lock.withLock { value = confirmed }
        }

        var confirmed: Bool {
            lock.withLock { value }
        }
    }

    private final class LateLifecycleReports: @unchecked Sendable {
        private let lock = NSLock()
        private var tasks: [Task<Void, Never>] = []

        func append(_ task: Task<Void, Never>) {
            lock.withLock { tasks.append(task) }
        }

        func snapshot() -> [Task<Void, Never>] {
            lock.withLock { tasks }
        }
    }

    private weak var stateSource: (any PlaybackReportingStateSource)?
    private let heartbeatInterval: Duration
    private let progressEveryTicks: Int
    let sharedReportPolicy = OcpPlaybackFlow()

    private var generation: UInt64 = 0
    private var session: Session?
    private var heartbeatTask: Task<Void, Never>?
    private var pendingLifecycleReport: Task<Void, Never>?
    private var pendingStoppedReport: Task<Void, Never>?
    private var pendingStoppedRequestID: PlaybackRequest.ID?
    private var pendingLateReportRepairs: [ReportKey: (generation: UInt64, task: Task<Void, Never>)] = [:]
    private var latestStoppedReportKey: ReportKey?
    private var lastCompletedStoppedRequestID: PlaybackRequest.ID?
    private var stoppedReportGeneration: UInt64 = 0
    private var triggeredTerminalRequestIDs: Set<PlaybackRequest.ID> = []

    init(
        stateSource: any PlaybackReportingStateSource,
        heartbeatInterval: Duration = .seconds(1),
        progressEveryTicks: Int = 10,
        precedingStoppedReport: Task<Void, Never>? = nil
    ) {
        self.stateSource = stateSource
        self.heartbeatInterval = heartbeatInterval
        self.progressEveryTicks = max(progressEveryTicks, 1)
        pendingStoppedReport = precedingStoppedReport
    }

    /// 干净收尾时 position 常停在片长前零点几秒（最后一帧的呈现位置不必恰好等于
    /// 片长），用这个窗口把「位置贴着片长的 `.stopped`」认成播完。
    ///
    /// ⚠️ 这只是**位置**容差，与错误处理无关。这一层仍然只认 `.stopped`：曾经的
    /// `isEndOfStream`（把片尾窗口内的 `.error` 也认成播完）已随 PR #74 拆除，
    /// 片尾的真错误照旧露徽章、不触发连播。
    ///
    /// 唯一的例外在**上游的 `PlayerState`**：那次拆除的理由是「内核 v0.3.0 之后
    /// 片尾不该再报错（上游 #169 尾读按 EOF 收口）」，而 2026-10-31 的真机日志
    /// 证明还有一条**不同层**的片尾 fatal——一次 seek 打断的读把 EIO 永久锁进
    /// FFmpeg 的 `AVIOContext.error`，之后首次读到 0 字节拿到的就是那条旧伤
    /// （`1824239290/Erika#4`）。`PlayerState.isStaleIOErrorInTail` 只对这一个
    /// 签名（片尾 + `av_read_frame` 的 `-5`）做折叠、且仅在会话尚未真失败时生效，
    /// 折叠后交出的是 `.stopped`，所以这一层不用改判据。
    private static let naturalEndPositionSlackSeconds: Double = 2.0

    private static func isReachedEnd(snapshot: PlaybackReportSnapshot?) -> Bool {
        guard let snapshot else { return false }
        return snapshot.durationSeconds > 0
            && snapshot.positionSeconds
                >= snapshot.durationSeconds - naturalEndPositionSlackSeconds
    }

    /// `stop()` 收口时是否该按「自然播完」触发终态事件。心跳分支共用同一判据。
    /// **只认 `.stopped`**：这条路径可能由宿主主动进入（关播放器 / 换控制器 /
    /// 退后台），把 `.error` 也当成播完，会在用户正拆台的时候反过来触发连播——
    /// `AppModel.playback` 的 didSet 里 `stop()` 甚至跑在
    /// `clearPlaybackSessionState()`（它会清 `activePlaybackIdentity`）之前。
    /// 唯一「先 stop 后清 identity」的调用点是 `AppModel.playback` 的 didSet，
    /// 而它只在注入时跑一次。若将来新增「播放中把 `AppModel.playback` 换成新控制器」
    /// 的路径，需要重新评估这里。
    private func isNaturalEnd(snapshot: PlaybackReportSnapshot?) -> Bool {
        guard let snapshot else { return false }
        if let decision = sharedDecision(snapshot: snapshot, mode: "inspect") { return decision.reachedEnd }
        return snapshot.state == .stopped && !snapshot.sourceOpenFailed && Self.isReachedEnd(snapshot: snapshot)
    }

    private func sharedDecision(snapshot: PlaybackReportSnapshot, mode: String,
                                ticks: UInt64 = 0, reportedPause: Bool = false) -> OcpPlaybackFlow.ReportDecision? {
        guard let policy = sharedReportPolicy else { return nil }
        do {
            return try policy.reportStep(state: snapshot.state.rawValue,
                                         positionSeconds: snapshot.positionSeconds,
                                         durationSeconds: snapshot.durationSeconds,
                                         sourceOpenFailed: snapshot.sourceOpenFailed, mode: mode,
                                         ticks: ticks, reportedPause: reportedPause, everyTicks: progressEveryTicks)
        } catch {
            // Failed shared decisions cannot authorize a new report or autoplay.
            return OcpPlaybackFlow.ReportDecision(action: "none", ticks: ticks,
                                                   reportedPause: reportedPause, reachedEnd: false)
        }
    }

    private func triggerTerminalIfNeeded(session: Session, reachedEnd: Bool) {
        guard !triggeredTerminalRequestIDs.contains(session.requestID) else { return }
        triggeredTerminalRequestIDs.insert(session.requestID)
        session.onTerminal(TerminalEvent(
            requestID: session.requestID,
            reachedEnd: reachedEnd
        ))
    }

    /// 上报超时时长（可注入：测试用短的）。
    nonisolated(unsafe) static var reportTimeout: Duration = .seconds(5)

    /// 带**真超时**地执行一次上报。
    ///
    /// 原实现是「到点 `task.cancel()`，然后仍然 `await task.value`」—— 那等的是任务
    /// **完成**而不是取消，所以只要 `PlaybackReporting` 的实现不响应取消，这个"超时"
    /// 就形同虚设。后果不只是慢一下：上报是一条串行链（`await precedingStop?.value`
    /// → `await startTask.value` → …），一个卡住的上报会把后面所有上报堵死，
    /// 表现为「上报静默失效」，而日志上看只是"网络慢"。
    ///
    /// 这里改成真正的竞速：谁先到点谁放行，**不等**落败方收尾。
    ///
    /// 到点只放行队列，不取消已发送的 HTTP 请求：客户端取消等待
    /// 不代表服务端已经处理完。保留原请求的响应，才有机会在它落库之后补报。
    private static func performWithTimeout(
        operation: @escaping @MainActor @Sendable () async -> Void
    ) async -> Task<Void, Never>? {
        let timeout = reportTimeout
        let work = Task { @MainActor in
            await operation()
        }
        let timedOut = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let gate = ResumeOnce(continuation)
            let timeoutTask = Task {
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                gate.resume(timedOut: true)
            }
            Task { @MainActor in
                await work.value
                if gate.resume(timedOut: false) {
                    timeoutTask.cancel()
                }
            }
        }
        return timedOut ? work : nil
    }

    /// 保证 continuation 只被恢复一次（操作先完成、或超时先到点）。
    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?

        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }

        @discardableResult
        func resume(timedOut: Bool) -> Bool {
            let pending = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(returning: timedOut)
            return pending != nil
        }
    }

    func start(
        reporter: any PlaybackReporting,
        context: PlaybackSessionContext,
        requestID: PlaybackRequest.ID,
        resumeSeconds: Double?,
        profileID: String? = nil,
        onStoppedConfirmed: (@MainActor @Sendable (String) async -> Void)? = nil,
        onTerminal: @escaping @MainActor @Sendable (TerminalEvent) -> Void
    ) {
        // Keep the coordinator correct even when a caller starts a new request
        // without first calling stop (AppModel normally does that explicitly).
        let precedingStop = stop() ?? pendingStoppedReport
        let reportKey = ReportKey(profileID: profileID, itemID: context.itemID)
        let lateLifecycleReports = LateLifecycleReports()
        generation &+= 1
        let sessionGeneration = generation
        let startTask = Task { [weak self] in
            await precedingStop?.value
            if let repair = self?.pendingLateReportRepairs.removeValue(forKey: reportKey) {
                lateLifecycleReports.append(repair.task)
            }
            if let lateReport = await Self.performWithTimeout(operation: {
                await reporter.reportPlaybackStart(context: context, positionSeconds: resumeSeconds ?? 0)
            }) {
                lateLifecycleReports.append(lateReport)
            }
        }
        let activeSession = Session(
            generation: sessionGeneration,
            reportKey: reportKey,
            reporter: reporter,
            context: context,
            requestID: requestID,
            startTask: startTask,
            lateLifecycleReports: lateLifecycleReports,
            onStoppedConfirmed: onStoppedConfirmed,
            onTerminal: onTerminal
        )
        session = activeSession

        heartbeatTask = Task { [weak self] in
            await startTask.value
            guard !Task.isCancelled else { return }
            var ticks: UInt64 = 0
            // 本次暂停是否已经报过（恢复播放时复位）。见下面的暂停分支。
            var reportedPause = false
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: self?.heartbeatInterval ?? .seconds(1))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled,
                      self.isCurrent(activeSession) else { return }
                guard let snapshot = self.stateSource?.playbackReportSnapshot(for: requestID) else {
                    continue
                }
                let decision = self.sharedDecision(snapshot: snapshot, mode: "heartbeat", ticks: ticks, reportedPause: reportedPause)
                if let decision {
                    ticks = decision.ticks
                    reportedPause = decision.reportedPause
                } else {
                    ticks &+= 1
                }

                let terminal = decision.map { $0.action == "stopped" }
                    ?? (snapshot.state == .stopped || snapshot.state == .error || snapshot.sourceOpenFailed)
                if terminal {
                    let precedingLifecycle = self.pendingLifecycleReport
                    self.pendingLifecycleReport = nil
                    let stopTask = self.enqueueStoppedReport(
                        session: activeSession,
                        positionSeconds: snapshot.positionSeconds,
                        precedingLifecycle: precedingLifecycle
                    )
                    await stopTask.value
                    guard self.isCurrent(activeSession) else { return }
                    self.session = nil
                    self.heartbeatTask = nil
                    let reachedEnd = self.isNaturalEnd(snapshot: snapshot)
                    self.triggerTerminalIfNeeded(session: activeSession, reachedEnd: reachedEnd)
                    return
                }

                if let decision {
                    if decision.action == "progress" {
                        _ = self.enqueueProgressReport(session: activeSession, snapshot: snapshot)
                    }
                    continue
                }

                // 暂停只报一次：位置已经不再前进，服务端拿到这一条就知道「停在哪 +
                // 现在是暂停」；之后每个 tick 重复发同一条纯属浪费 —— 实测暂停挂机会
                // 每 10 s 发一次真实 POST（**360 次/小时**），而载荷逐字相同。
                // 恢复播放后复位，照常按 progressEveryTicks 上报。
                if snapshot.state == .paused {
                    if !reportedPause {
                        reportedPause = true
                        _ = self.enqueueProgressReport(
                            session: activeSession,
                            snapshot: snapshot
                        )
                    }
                    continue
                }
                reportedPause = false

                if ticks % UInt64(self.progressEveryTicks) == 0 {
                    _ = self.enqueueProgressReport(
                        session: activeSession,
                        snapshot: snapshot
                    )
                }
            }
        }
    }

    /// Immediately snapshots progress for backgrounding. Terminal states are
    /// finalized instead, matching the normal heartbeat path.
    @discardableResult
    func reportBackgroundSnapshot() -> BackgroundReport? {
        guard let session,
              let snapshot = stateSource?.playbackReportSnapshot(for: session.requestID)
        else { return nil }
        let decision = sharedDecision(snapshot: snapshot, mode: "background")
        let terminal = decision.map { $0.action == "stopped" }
            ?? (snapshot.state == .stopped || snapshot.state == .error || snapshot.sourceOpenFailed)
        if terminal {
            guard let task = stop() else { return nil }
            return .terminal(task)
        }
        return .progress(enqueueProgressReport(session: session, snapshot: snapshot))
    }

    /// Finalizes the active session using the current position. Safe to call
    /// repeatedly; natural EOF and explicit dismissal share the same stop queue.
    @discardableResult
    func stop() -> Task<Void, Never>? {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        guard let activeSession = session else { return pendingStoppedReport }
        let snapshot = stateSource?.playbackReportSnapshot(for: activeSession.requestID)
        let precedingLifecycle = pendingLifecycleReport
        pendingLifecycleReport = nil
        session = nil

        let reachedEnd = isNaturalEnd(snapshot: snapshot)
        if reachedEnd {
            triggerTerminalIfNeeded(session: activeSession, reachedEnd: true)
        }

        return enqueueStoppedReport(
            session: activeSession,
            positionSeconds: snapshot?.positionSeconds ?? 0,
            precedingLifecycle: precedingLifecycle
        )
    }

    private func isCurrent(_ candidate: Session) -> Bool {
        session?.generation == candidate.generation
            && session?.requestID == candidate.requestID
    }

    private func enqueueProgressReport(
        session: Session,
        snapshot: PlaybackReportSnapshot
    ) -> Task<Void, Never> {
        let precedingLifecycle = pendingLifecycleReport
        let task = Task { [weak self] in
            await session.startTask.value
            await precedingLifecycle?.value
            guard let self, !Task.isCancelled, self.isCurrent(session) else { return }
            if let lateReport = await Self.performWithTimeout(operation: {
                await session.reporter.reportPlaybackProgress(
                    context: session.context,
                    positionSeconds: snapshot.positionSeconds,
                    isPaused: snapshot.state == .paused
                )
            }) {
                session.lateLifecycleReports.append(lateReport)
            }
        }
        pendingLifecycleReport = task
        return task
    }

    private func enqueueStoppedReport(
        session: Session,
        positionSeconds: Double,
        precedingLifecycle: Task<Void, Never>?
    ) -> Task<Void, Never> {
        if lastCompletedStoppedRequestID == session.requestID {
            return Task {}
        }
        if pendingStoppedRequestID == session.requestID,
           let pendingStoppedReport {
            return pendingStoppedReport
        }

        let precedingStop = pendingStoppedReport
        stoppedReportGeneration &+= 1
        let stopGeneration = stoppedReportGeneration
        let reportKey = session.reportKey
        latestStoppedReportKey = reportKey
        let task = Task { [weak self] in
            await precedingStop?.value
            await session.startTask.value
            await precedingLifecycle?.value
            let lateLifecycleReports = session.lateLifecycleReports.snapshot()
            let stopConfirmation = ConfirmationBox()
            let lateStop = await Self.performWithTimeout {
                let confirmed = await session.reporter.reportPlaybackStoppedWithConfirmation(
                    context: session.context,
                    positionSeconds: positionSeconds
                )
                stopConfirmation.set(confirmed)
            }
            guard let self else { return }
            if !lateLifecycleReports.isEmpty || lateStop != nil {
                let repair = Task { [weak self] in
                    for lateReport in lateLifecycleReports {
                        await lateReport.value
                    }
                    await lateStop?.value
                    guard self?.pendingLateReportRepairs[reportKey]?.generation == session.generation else { return }
                    let confirmed: Bool
                    if !lateLifecycleReports.isEmpty {
                        confirmed = await session.reporter.reportPlaybackStoppedWithConfirmation(
                            context: session.context,
                            positionSeconds: positionSeconds
                        )
                    } else {
                        confirmed = stopConfirmation.confirmed
                    }
                    guard let self, self.pendingLateReportRepairs[reportKey]?.generation == session.generation else { return }
                    self.pendingLateReportRepairs[reportKey] = nil
                    if confirmed {
                        await session.onStoppedConfirmed?(session.context.itemID)
                    }
                }
                self.pendingLateReportRepairs[reportKey] = (session.generation, repair)
            } else if stopConfirmation.confirmed {
                await session.onStoppedConfirmed?(session.context.itemID)
            }
            guard self.stoppedReportGeneration == stopGeneration else { return }
            self.lastCompletedStoppedRequestID = session.requestID
            self.pendingStoppedReport = nil
            self.pendingStoppedRequestID = nil
        }
        pendingStoppedReport = task
        pendingStoppedRequestID = session.requestID
        return task
    }

    func lateReportRepairTask() -> Task<Void, Never>? {
        latestStoppedReportKey.flatMap { pendingLateReportRepairs[$0]?.task }
    }
}
