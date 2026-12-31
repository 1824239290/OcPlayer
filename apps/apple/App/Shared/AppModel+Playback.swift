import CoreModel
import BangumiKit
import DanmakuKit
import DiagnosticsKit
import Foundation
import JellyfinKit
import PlaybackKit
import OcPlayerCore

extension AppModel {
    // MARK: - 弹幕设置（弹弹play 网关）

    func updateDanmakuGateway(urlString: String, apiKey: String) async {
        // Commit both values before restarting. This avoids ever pairing a new
        // gateway host with the previously saved credential.
        danmakuModel.updateGateway(urlString: urlString, apiKey: apiKey)
        // Bangumi 登录与弹幕共用同一个网关：设置变了要同步给 BangumiKit，
        // 否则换 Key 之后 Bangumi 授权还在用旧 Key。
        await bangumi.applyGatewayConfiguration(bangumiGatewayConfiguration)
        restartDanmakuForCurrentPlayback()
    }

    func setDanmakuAutoLoadingEnabled(_ enabled: Bool) {
        danmakuModel.danmaku.setAutoLoadingEnabled(enabled)
        if enabled { restartDanmakuForCurrentPlayback() }
    }

    // MARK: - 播放串联（UI 只调这里，不自己拼 URL）

    func play(
        _ item: MediaItem,
        resumeSeconds: Double?,
        assetID: String? = nil,
        launchOrigin: PlaybackLaunchOrigin? = nil
    ) {
        // 同一剧目重复点击：复用在飞的解析任务，不要 cancel 重来——
        // 否则每次点击都打断 PlaybackInfo 请求，越点越慢、永远跑不完。
        if case .loading = playbackPreparation, retryPlaybackItem?.id == item.id, assetID == nil {
            return
        }
        cancelPlaybackOpen()
        // 用户发起的播放 = 一轮新的候选序列，自动换源的计数与已试列表从这里归零。
        // 换源（`handlePlaybackOpenFailure`）自己重播时**不走这里**，
        // 所以计数只会被用户动作重置，不会因为换源一轮就白重置一次。
        sourceFailoverCount = 0
        sourceFailoverAttempts = []
        retryPlaybackItem = item
        retryPlaybackAssetID = assetID
        // 播放器已在屏上（自动连播下一集 / 播中重试）时不跑卡片放大，避免在视频之上重放全屏展开。
        playbackLaunchOrigin = presentedPlayer == nil ? launchOrigin : nil
        playbackLaunchStartedAt = ContinuousClock().now
        playbackPreparation = .loading(title: item.name)
        AppDiagnostics.logInfo("play() 进入加载态", fields: ["title": .string(item.name)])
        let generation = playbackOpenGeneration
        playbackOpenTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.playbackOpenGeneration == generation {
                    self.playbackOpenTask = nil
                }
            }
            if self.activeFileSourceID != nil {
                await self.openFileLibraryPlayback(item: item, resumeSeconds: resumeSeconds, assetID: assetID)
            } else {
                await self.openPlayback(item: item, resumeSeconds: resumeSeconds)
            }
            AppDiagnostics.logInfo("play() 加载态结束", fields: ["preparation": .string(String(describing: self.playbackPreparation))])
        }
    }

    func cancelPlaybackOpen() {
        AppDiagnostics.logInfo("cancelPlaybackOpen 取消播放准备")
        try? playbackFlow?.invalidate()
        if let client = playbackFlow?.client { _ = try? client.call("playbackPreparation.invalidate") }
        playbackOpenGeneration &+= 1
        playbackOpenTask?.cancel()
        playbackOpenTask = nil
        preparationDismissTask?.cancel()
        preparationDismissTask = nil
        dismissFollowUpTask?.cancel()
        dismissFollowUpTask = nil
        lateReportRefreshTask?.cancel()
        lateReportRefreshTask = nil
        playbackPreparation = nil
        playbackLaunchOrigin = nil
        playbackLaunchStartedAt = nil
        danmakuModel.danmaku.cancel()
    }

    /// 取消正在解析的播放准备（loading 层「取消」按钮入口）：
    /// 准备阶段（URI 未就绪）→ 只撤 loading 回列表；
    /// 内核阶段（PlayerScreen 已 present）→ 连播放器一起退出。
    func cancelPlaybackOpening() {
        if presentedPlayer != nil {
            dismissPlayer()
        } else {
            cancelPlaybackOpen()
        }
    }

    @MainActor
    func openPlayback(item: MediaItem, resumeSeconds: Double?) async {
        guard let server else { return }
        finishReporting()
        let generation = playbackOpenGeneration
        do {
            let outcome = try await PlaybackPreparationWorkflow.prepare(
                item: item, resumeSeconds: resumeSeconds, server: server,
                home: { [weak self] in (self?.home.nextUp ?? [], self?.home.resume ?? []) },
                coreClient: playbackFlow?.client,
                onResolved: { [weak self] title in
                    guard let self, self.playbackOpenGeneration == generation else { return }
                    if case .loading = self.playbackPreparation { self.playbackPreparation = .loading(title: title) }
                },
                onFallback: { selected, error in
                    AppDiagnostics.logWarning("PlaybackInfo 失败，回退直连", fields: ["item": .string(selected.name), "error": .string(error)])
                },
                onReady: { [weak self] prepared in
                    guard let self, self.playbackOpenGeneration == generation, !Task.isCancelled else { return }
                    self.presentPlayback(title: prepared.title, uri: prepared.uri, authHeader: prepared.authHeader,
                        resumeSeconds: prepared.resumeSeconds, item: prepared.item, sessionContext: prepared.context,
                        alternates: prepared.alternates.map { .init(id: $0.id, label: $0.label, uri: $0.uri, authHeader: $0.authHeader, sessionContext: $0.context) })
                })
            guard !Task.isCancelled, playbackOpenGeneration == generation else { return }
            switch outcome {
            case .presented: break
            case let .noContent(title, error): playbackPreparation = .failed(title: title, error: error)
            case let .failed(title, error, phase, _):
                playbackPreparation = .failed(title: title, error: error)
                AppDiagnostics.logWarning(phase == "resolve" ? "播放剧集解析失败" : "播放信息获取失败", fields: ["item": .string(item.name), "error": .string(error)])
            }
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, playbackOpenGeneration == generation else { return }
            playbackPreparation = .failed(title: item.name, error: "播放准备失败：\(error)")
            AppDiagnostics.logWarning("Core 播放准备失败", fields: ["error": .string("\(error)")])
        }
    }

    /// 把浏览层条目归一化为可直接播放的叶子条目。
    /// 电影 / 集数 / 音频等已经是叶子，剧集则优先复用首页 nextUp / resume，避免额外请求。
    /// （半集会从「接下来看」去重进「继续观看」，所以 resume 也是该集的落点。）
    /// 合集是**容器**：解析成里面第一个可播的成员，绝不把合集自身的 id 送去协商。
    func resolvePlayableItem(for item: MediaItem, server: any MediaServer) async throws -> MediaItem? {
        try await PlaybackPreparationWorkflow.resolve(item: item, server: server,
            home: { [weak self] in (self?.home.nextUp ?? [], self?.home.resume ?? []) }, coreClient: playbackFlow?.client)
    }

    /// 解析不出可播条目时的用户可见文案（按条目类型说清楚是哪种情况）。
    nonisolated static func noPlayableContentMessage(for item: MediaItem) -> String {
        switch item.kind {
        case .boxSet:
            return "这个合集里还没有可播放的内容"
        case .series:
            return "该剧没有可播放的剧集"
        default:
            return "这个条目没有可播放的内容"
        }
    }

    func presentPlayback(
        title: String,
        uri: String,
        authHeader: String?,
        resumeSeconds: Double?,
        item: MediaItem,
        sessionContext: PlaybackSessionContext,
        alternates: [PlaybackAlternate] = [],
        recoveryFrom: (requestID: PlaybackRequest.ID, generation: UInt64)? = nil
    ) {
        let request = PlaybackRequest(
            title: title,
            uri: uri,
            authHeader: authHeader,
            resumeSeconds: resumeSeconds,
            sessionContext: sessionContext,
            alternates: alternates
        )
        if let flow = playbackFlow {
            do {
                if let recoveryFrom {
                    guard let sourceID = sessionContext.mediaSourceID,
                          try flow.adopt(fromRequestID: recoveryFrom.requestID.uuidString,
                                         generation: recoveryFrom.generation,
                                         requestID: request.id.uuidString, sourceID: sourceID) else { return }
                } else {
                    try beginSharedPlaybackFlow(for: request)
                }
                projectSharedPlaybackFlow()
            } catch {
                AppDiagnostics.logWarning("Core 播放请求登记失败", fields: ["error": .string(error.localizedDescription)])
                return
            }
        }
        playback?.prepareForPresentation(request)
        if let profile = server?.profile {
            playback?.startLocalViewingRecord(sourceID: ServerViewingHistory.sourceID(for: profile), item: item)
        }
        // URI 已就绪但内核未出帧：loading 层继续盖住 PlayerScreen，
        // 等 state 到 ready/playing 再清 preparation，消除
        // 「loading 退出后还要再等内核 open」的两段式等待。
        presentedPlayer = request
        schedulePreparationDismiss(for: request)
        retryPlaybackItem = item
        nowPlayingItem = item
        startReporting(item: item, resumeSeconds: resumeSeconds, request: request)
        startDanmaku(for: request, item: item)
        loadChapterMetadata(for: request, item: item)
    }

    // MARK: - L1 自动换源

    /// 一次请求最多自动换几次源。
    ///
    /// 3 是**上限**不是目标：多版本条目正常只有 2–4 条，设 3 既覆盖常见情形，
    /// 又能挡住「两个源互相拖累」时的反复横跳——那种情况下用户看到的是
    /// 「转圈 → 报错 → 转圈」，而日志里因为每次都是新 request id，
    /// 看起来像一串互不相关的新播放请求，最难定位。
    static let maximumSourceFailovers = 3

    /// 打开失败（控制器在同一刻回调，不等 loading 轮询）。
    ///
    /// ## 为什么不在这里 `await` 任何东西
    ///
    /// 这个回调从 `finishOpenFailure` 里同步发出，那一刻控制器正在收尾
    /// （已 `resetEngine`、已落错误态）。在回调里直接重开会在同一个调用栈上
    /// 叠一次 open，容易和新会话的收尾互相踩。所以只做决策，真正开播丢回主队列。
    func handlePlaybackOpenFailure(
        requestID: PlaybackRequest.ID,
        kind: PlaybackOpenErrorKind
    ) {
        // 只处理当前这条请求：换片 / 退出后，旧请求的失败与现在的播放无关。
        guard let request = presentedPlayer, request.id == requestID else { return }
        // A new item may still be resolving while the old player is presented.
        guard playbackPreparation == nil || playbackOpenTask == nil else { return }
        if let flow = playbackFlow {
            do {
                if flow.snapshot.playbackRequestId != requestID.uuidString {
                    try beginSharedPlaybackFlow(for: request)
                }
                let item = nowPlayingItem ?? retryPlaybackItem
                let decision = try flow.failed(requestID: requestID.uuidString, kind: kind.rawValue, hasItem: item != nil)
                guard decision.action != "ignored" else { return }
                projectSharedPlaybackFlow()
                switch decision.action {
                case "manual": finishManualSourceFailover(request: request, lastKind: kind)
                case "switch":
                    guard let item, let next = request.alternates.first,
                          next.id == decision.snapshot.pendingSourceId,
                          let context = next.sessionContext else { return }
                    AppDiagnostics.logWarning("自动换源", fields: [
                        "title": .string(request.title), "attempt": .integer(Int64(decision.snapshot.failoverCount)),
                        "from_source": .string(request.sessionContext?.mediaSourceID ?? "nil"),
                        "to_source": .string(next.id), "kind": .string(kind.rawValue),
                        "remaining": .integer(Int64(request.alternates.count - 1)),
                    ])
                    let generation = playbackOpenGeneration
                    Task { @MainActor [weak self] in
                        guard let self, self.playbackOpenGeneration == generation,
                              self.presentedPlayer?.id == requestID else { return }
                        self.presentPlayback(title: request.title, uri: next.uri,
                                             authHeader: next.authHeader, resumeSeconds: request.resumeSeconds,
                                             item: item, sessionContext: context,
                                             alternates: Array(request.alternates.dropFirst()),
                                             recoveryFrom: (requestID, decision.snapshot.generation))
                    }
                default: break
                }
            } catch {
                AppDiagnostics.logWarning("Core 换源决策失败", fields: ["error": .string(error.localizedDescription)])
            }
            return
        }
        // 先记账再决策：`sourceFailoverAttempts` 要能在「全失败」时说出
        // 试过哪几条、各自哪一类。`.aborted` 也记——它是「用户自己取消的」，
        // 与「源有问题」在事后看日志时是两件事。
        sourceFailoverAttempts.append((sourceID: request.sessionContext?.mediaSourceID, kind: kind))
        // 主动放弃不算失败（换片、用户取消）：不换源、不弹二次错误。
        guard kind.allowsSourceFailover else {
            AppDiagnostics.logInfo("open 失败但该类不换源", fields: [
                "kind": .string(kind.rawValue),
                "title": .string(request.title),
            ])
            return
        }
        guard sourceFailoverCount < Self.maximumSourceFailovers else {
            finishManualSourceFailover(request: request, lastKind: kind)
            return
        }
        guard !request.alternates.isEmpty else {
            if sourceFailoverCount > 0 { finishManualSourceFailover(request: request, lastKind: kind) }
            return
        }
        // 没有可播条目就没有「换源」这件事可言：presentPlayback 需要它来重建上报
        // 与弹幕上下文。宁可按原样停在错误态，也不要带着空条目开出一条半残会话。
        guard let item = nowPlayingItem ?? retryPlaybackItem else { return }

        let next = request.alternates[0]
        let remaining = Array(request.alternates.dropFirst())
        sourceFailoverCount += 1

        AppDiagnostics.logWarning("自动换源", fields: [
            "title": .string(request.title),
            "attempt": .integer(Int64(sourceFailoverCount)),
            "from_source": .string(request.sessionContext?.mediaSourceID ?? "nil"),
            "to_source": .string(next.id),
            "kind": .string(kind.rawValue),
            "remaining": .integer(Int64(remaining.count)),
        ])

        // 会话上下文是换源的要害：`sessionContext.mediaSourceID` 决定进度写到哪个源。
        // 拿不到新源自己的上下文就宁可不换 —— 用旧上下文会「不崩不红、数据静默写错」。
        guard let nextContext = next.sessionContext else {
            finishManualSourceFailover(request: request, lastKind: kind)
            return
        }
        // 换源 = 重开一条新请求（新 id、新 sessionContext、新上报会话），
        // 不是在原请求里改 uri。原请求的会话已按正常流程收尾，Stopped 会带着
        // 旧 mediaSourceID 正确落库——这正是「原地改 uri 会把进度写到错源」
        // 那个坑的规避方式。
        let failover = PlaybackRequest(
            title: request.title,
            uri: next.uri,
            authHeader: next.authHeader,
            resumeSeconds: request.resumeSeconds,
            sessionContext: nextContext,
            alternates: remaining
        )
        let failoverGeneration = playbackOpenGeneration
        Task { @MainActor [weak self] in
            guard let self, self.playbackOpenGeneration == failoverGeneration else { return }
            // 决策与开播之间可能已经换片 / 退出：再核一次，避免把用户已经
            // 离开的片重新拉起来。
            guard self.presentedPlayer?.id == requestID else { return }
            self.presentPlayback(
                title: failover.title,
                uri: failover.uri,
                authHeader: failover.authHeader,
                resumeSeconds: failover.resumeSeconds,
                item: item,
                sessionContext: nextContext,
                alternates: remaining
            )
        }
    }

    private func beginSharedPlaybackFlow(for request: PlaybackRequest) throws {
        try playbackFlow?.begin(requestID: request.id.uuidString,
                                sourceID: request.sessionContext?.mediaSourceID,
                                alternates: request.alternates.map { ["id": $0.id, "hasSessionContext": $0.sessionContext != nil] })
    }

    private func projectSharedPlaybackFlow() {
        guard let snapshot = playbackFlow?.snapshot else { return }
        sourceFailoverCount = snapshot.failoverCount
        sourceFailoverAttempts = snapshot.attempts.compactMap { attempt in
            guard let kind = PlaybackOpenErrorKind(rawValue: attempt.kind) else { return nil }
            return (sourceID: attempt.sourceId, kind: kind)
        }
    }

    /// 候选源全部试完 / 超过上限：停在错误态，并把「试过哪几条、各自什么类」说清楚。
    ///
    /// 只报「播放失败」时用户无从判断下一步；报「已试 2 条：网络 / 鉴权」
    /// 才能让他决定是重试（换网）还是换片（换源）。
    private func finishManualSourceFailover(
        request: PlaybackRequest,
        lastKind: PlaybackOpenErrorKind
    ) {
        let tried = sourceFailoverAttempts
        let summary: String
        if tried.isEmpty {
            summary = lastKind.label
        } else {
            let parts = tried.map { $0.kind.label }.joined(separator: " / ")
            summary = "已试 \(tried.count) 条源：\(parts)"
        }
        playback?.setupError = summary
        playback?.setupErrorKind = lastKind
        AppDiagnostics.logWarning("自动换源已用尽", fields: [
            "title": .string(request.title),
            "tried": .integer(Int64(tried.count)),
            "last_kind": .string(lastKind.rawValue),
        ])
    }

    /// 等 playback 内核真正渲染出首帧再撤 loading 层：state 到 ready/playing 只代表
    /// 文件加载完、播放启动，首帧像素可能还在渲染管线上——那时撤 loading 会让
    /// 还没上屏的（空）视频层露出来，出现白闪。
    /// 同时保底 400ms 显示时间：加载太快时 loading 闪现一下就消失会晃眼，
    /// 保底让 loading 有完整的「出现→稳定→淡出」节奏。
    /// 用 request id 绑定：换片 / 重开时旧任务自动失效，不会提前或延后撤别人的 loading。
    /// 轮询循环的**总时限**（`P2-34`）。
    ///
    /// ## ⚠️ 必须**大于**打开看门狗
    ///
    /// 看门狗（`PlaybackController.openWatchdogTimeout`，60 s）是 open 阶段的真实上限，
    /// 到点会报「连接媒体服务器超时」并撤 loading。
    ///
    /// **第一版我把这里设成了 30 s，那是一个回归**：30 s 到点只撤 loading、
    /// `presentedPlayer` 不动 → 露出 `PlayerScreen`，而此时首帧没出、state 还是
    /// `.opening`/`.ready` —— **`showsBufferingIndicator` 只对 `.playing` 为真**，
    /// 所以那 30 秒是**纯黑屏、无转圈、无文案**，直到 60 s 看门狗才出错误徽章。
    /// 等于把一个「有反馈的等待」变成了「无反馈的黑屏」。
    ///
    /// 现在取看门狗 + 30 s 余量：正常路径 loading 一直有反馈；真到 90 s 还没结果，
    /// 看门狗的错误徽章早已出现，这个循环只是兜底收尾。
    nonisolated static var preparationDismissDeadline: Duration {
        PlaybackController.openWatchdogDefault + .seconds(30)
    }

    /// 轮询循环的**单步决策**（纯函数，可表驱动测试）。
    ///
    /// ## 为什么把整个判定抽出来
    ///
    /// 第一版我只抽了 `elapsed > deadline` 这一条，结果是：**把循环里对它的调用
    /// 整段删掉，4 条用例仍然全绿** —— 测试完全不在生产路径上（审查实测）。
    /// 只测一个布尔表达式等于在测 `>` 运算符。
    ///
    /// 现在抽的是**完整决策**：循环的每一个退出分支都在这里，循环体只剩
    /// 「取状态 → 调它 → 按结果清态返回」。
    ///
    /// ## ⚠️ 覆盖边界（不假装覆盖得更多）
    ///
    /// 表驱动用例覆盖的是**这个函数里的分支逻辑**（哪条先判、各返回什么）。
    /// 它**不覆盖「循环是否真的调用了它」** —— 审查实测过：把循环里对它的调用
    /// 整段删掉，用例仍然全绿。要覆盖那一层，得给 `PlaybackController` 注入
    /// 一个可卡住首帧的桩、让循环真的跑起来，那需要改 `AppModel.playback` 的类型
    /// （现在是具体类型不是协议），成本远超本次范围。
    ///
    /// 所以这里的诚实表述是：**分支逻辑有测试、接线没有**。接线靠代码评审保障
    /// （这点在 PR 说明里也写明了）。
    nonisolated static func preparationDismissDecision(
        isCurrentRequest: Bool,
        hasPlayback: Bool,
        hasRenderedFirstFrame: Bool,
        state: PlaybackState,
        hasSetupError: Bool,
        playingSince: Duration?,
        elapsed: Duration,
        deadline: Duration
    ) -> PreparationDismissDecision {
        // 换片 / 关闭：loading 已不归我管。
        guard isCurrentRequest else { return .stop }
        // 控制器没了（极端情况）：宁可退回两段式也别让 loading 永转。
        guard hasPlayback else { return .clearLoading }
        // 首帧已上屏 → 无论当前 state（哪怕已被暂停）都可以撤 loading。
        if hasRenderedFirstFrame { return .clearLoading }
        // 内核打开失败 / App 层 setupError：撤 loading，让错误徽章接管。
        if state == .error || hasSetupError { return .clearLoading }
        // 纯音频 / 首帧迟迟不来的兜底：playing 持续够久仍无帧就放行。
        if state == .playing, let since = playingSince,
           elapsed - since > Self.playingWithoutFrameGrace {
            return .clearLoading
        }
        // `P2-34`：总时限兜底 —— 上面每一条都可能一直不成立
        // （`.ready` 饿死、loading 期间被暂停在首帧前…），没有这条就是永久轮询。
        if elapsed > deadline { return .clearLoading }
        return .wait
    }

    /// `.playing` 但迟迟没有首帧时，等多久就放行（交给下方缓冲转圈）。
    nonisolated static let playingWithoutFrameGrace: Duration = .seconds(2.5)

    /// `preparationDismissDecision` 的返回：继续等 / 清掉 loading / 直接停（不动 UI）。
    enum PreparationDismissDecision: Equatable {
        /// 继续下一轮轮询。
        case wait
        /// 清掉准备态并结束。
        case clearLoading
        /// 结束但**不动**准备态（loading 已归别的请求管）。
        case stop
    }

    func schedulePreparationDismiss(
        for request: PlaybackRequest,
        deadline: Duration = AppModel.preparationDismissDeadline
    ) {
        preparationDismissTask?.cancel()
        let launchOrigin = playbackLaunchOrigin
        let launchStartedAt = playbackLaunchStartedAt
        let reduceMotion = playbackReduceMotion
        preparationDismissTask = Task { @MainActor [weak self, weak playback] in
            let clock = ContinuousClock()
            let startTime = clock.now
            let zoomStartTime = launchStartedAt ?? startTime
            let minHold = PlaybackLaunchTiming.minimumHold(for: launchOrigin, reduceMotion: reduceMotion)
            var playingSince: ContinuousClock.Instant?
            while let self, !Task.isCancelled {
                // 仅当有卡片原位放大且未开减弱动态效果时，保底等满 220 ms（自用户点击起算），
                // 让卡片放大贴合视窗后再交叉融出首帧；其余路径（剧照推入 / 本地文件 / 减弱动态）
                // 为 0 ms，首帧一到立刻揭幕（转圈本身延迟 280 ms 才显现，不再有闪现问题）。
                let hasFrame = playback?.engine?.hasRenderedFirstFrame == true
                if hasFrame, minHold > .zero, clock.now - zoomStartTime < minHold {
                    do {
                        try await Task.sleep(until: zoomStartTime + minHold, clock: clock)
                    } catch {
                        return
                    }
                }

                // 在 `.playing` 且无帧时记录起点（2.5 s 宽限的锚点）。
                let state = playback?.state.state ?? .idle
                if state == .playing {
                    if playingSince == nil { playingSince = clock.now }
                } else {
                    playingSince = nil
                }

                // ## `P2-34`：所有退出分支都在这个纯函数里
                //
                // 循环体只负责取状态 + 按决策执行 —— 这样**表驱动用例覆盖的就是
                // 生产逻辑本身**，任何一条分支被删或改错都会被抓住。
                // （第一版只抽了「是否超时」一条，导致把调用整段删掉测试仍全绿。）
                let elapsed = clock.now - startTime
                let decision = Self.preparationDismissDecision(
                    isCurrentRequest: self.presentedPlayer?.id == request.id,
                    hasPlayback: playback != nil,
                    hasRenderedFirstFrame: hasFrame,
                    state: state,
                    hasSetupError: playback?.setupError != nil,
                    playingSince: playingSince.map { $0 - startTime },
                    elapsed: elapsed,
                    deadline: deadline
                )
                switch decision {
                case .wait:
                    break
                case .clearLoading:
                    self.playbackPreparation = nil
                    return
                case .stop:
                    return
                }

                do {
                    try await Task.sleep(for: PlaybackLaunchTiming.pollInterval(elapsed: elapsed))
                } catch {
                    return
                }
            }
        }
    }

    /// 本地文件（onOpenURL / 设置页 / 自检）：不走 Jellyfin，直接上覆盖层。
    /// 本地播放不依赖服务器 —— 登录页挡着就直接越过。
    /// loading 层与 Jellyfin 路径共用：等首帧/保底时长后再撤，避免黑一下再出画。
    func presentLocalFile(_ url: URL) {
        guard url.isFileURL else {
            AppDiagnostics.logWarning("拒绝非文件 URL 进入本地播放", fields: [
                "scheme": .string(url.scheme ?? "nil"),
            ])
            return
        }
        if phase == .onboarding { phase = .ready }
        cancelPlaybackOpen()
        retryPlaybackItem = nil
        retryPlaybackAssetID = nil
        finishReporting()
        let request = PlaybackRequest(
            title: url.lastPathComponent,
            uri: url.path,
            securityScopedURL: url
        )
        playbackLaunchOrigin = nil
        playbackLaunchStartedAt = ContinuousClock().now
        playbackPreparation = .loading(title: request.title)
        playback?.prepareForPresentation(request)
        playback?.startLocalViewingRecord(sourceID: AppPlaybackHistoryStore.localSourceID,
                                         item: AppPlaybackRecorder.localItem(for: request))
        presentedPlayer = request
        schedulePreparationDismiss(for: request)
        startDanmaku(for: request, item: nil)
    }

    /// 直连链接（设置页入口）：请求由 `PlaybackController.request(uri:token:)` 构造好。
    func presentRequest(_ request: PlaybackRequest) {
        if phase == .onboarding { phase = .ready }
        cancelPlaybackOpen()
        retryPlaybackItem = nil
        retryPlaybackAssetID = nil
        finishReporting()
        playbackLaunchOrigin = nil
        playbackLaunchStartedAt = ContinuousClock().now
        playbackPreparation = .loading(title: request.title)
        playback?.prepareForPresentation(request)
        playback?.startLocalViewingRecord(sourceID: request.fileLibraryIdentity.map { "file-library:\($0.sourceID)" } ?? AppPlaybackHistoryStore.localSourceID,
                                         item: AppPlaybackRecorder.localItem(for: request))
        presentedPlayer = request
        schedulePreparationDismiss(for: request)
        startDanmaku(for: request, item: nil)
        if request.fileLibraryIdentity != nil { startFileLibraryProgress(for: request) }
    }

    /// 异步加载当前源的章节与可跳过片段(耗时网络请求,不阻塞呈现)。
    /// 只对 Jellyfin 源生效(有 sessionContext.itemID);本地文件静默跳过。
    /// 用 activePlaybackIdentity 做守卫,换片 / 退出自动失效。
    func loadChapterMetadata(for request: PlaybackRequest, item: MediaItem) {
        guard item.kind != .series, item.kind != .season,
              let server,
              let itemID = request.sessionContext?.itemID else { return }
        let identity = ActivePlaybackIdentity(
            sessionGeneration: sessionGeneration,
            itemID: item.id,
            requestID: request.id
        )
        Task { @MainActor [weak self, weak playback] in
            guard let self, let playback,
                  self.activePlaybackIdentity == identity,
                  self.presentedPlayer?.id == request.id,
                  !Task.isCancelled
            else { return }
            await playback.loadChapters(server: server, for: request, isMovie: item.kind == .movie)
        }
    }

    func startDanmaku(for request: PlaybackRequest, item: MediaItem?) {
        let context: DanmakuPlaybackContext
        if let item, let server {
            context = .jellyfin(
                item: item,
                request: request,
                serverProfileID: server.profile.id
            )
        } else if let item, let sourceID = activeFileSourceID {
            context = .fileLibrary(
                item: item,
                request: request,
                sourceID: sourceID
            )
        } else {
            context = .standalone(request: request)
        }
        danmakuModel.danmaku.start(
            context: context,
            configuration: dandanplayConfiguration,
            playback: playback
        )
    }

    func restartDanmakuForCurrentPlayback() {
        guard let request = presentedPlayer else { return }
        startDanmaku(for: request, item: nowPlayingItem)
    }

    /// 剧集级 TMDB ID（TheIntroDB 跳过片头源用）。
    func seriesTmdbID(for seriesID: String) async -> Int? {
        if let sourceID = activeFileSourceID {
            guard let detail = try? await fileLibrary.detail(sourceID: sourceID, itemID: seriesID) else { return nil }
            return FileLibraryProjection.mediaItem(detail.item).tmdbID.flatMap(Int.init)
        }
        // 仓储的条目投影里就有 tmdbID（进过详情的剧集直接命中），
        // 不必为弹幕链路重拉一次含 People/Genres 的完整详情。
        if let cached = await metadata.cachedItem(itemID: seriesID),
           let tmdbID = cached.value.tmdbID.flatMap(Int.init) {
            return tmdbID
        }
        guard let item = try? await metadata.refreshItem(itemID: seriesID) else { return nil }
        return item.tmdbID.flatMap(Int.init)
    }

    var dandanplayConfiguration: DandanplayConfiguration? {
        guard danmakuModel.dandanplayStore.isConfigured else { return nil }
        return DandanplayConfiguration(
            baseURL: danmakuModel.dandanplayStore.gatewayURL,
            apiKey: danmakuModel.dandanplayStore.apiKey,
            userAgent: Self.dandanplayUserAgent
        )
    }

    /// Bangumi OAuth 走同一个网关与同一把 Key（需含 `bgm:oauth` scope）。
    var bangumiGatewayConfiguration: BangumiGatewayConfiguration? {
        guard let configuration = dandanplayConfiguration else { return nil }
        return BangumiGatewayConfiguration(
            baseURL: configuration.baseURL,
            apiKey: configuration.apiKey,
            userAgent: configuration.userAgent)
    }

    static var dandanplayUserAgent: String {
        #if os(macOS)
        let platform = "macOS"
        #else
        let platform = "iOS"
        #endif
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "unknown"
        #endif
        return "OcPlay/\(ClientIdentity.marketingVersion) (\(platform); \(architecture))"
    }

    func dismissPlayer() {
        cancelPlaybackOpen()
        retryPlaybackItem = nil
        retryPlaybackAssetID = nil
        let stopped = finishReporting()   // 退出播放器 → Stopped,服务器记下续播位置
        // 引擎可能还在跑(loading 取消、自然播完自动关闭这两条路没停过引擎):
        // 兜底停掉,避免音频残留。正常关闭路径(closePlayer)已先 stopPlayback,
        // engineIsActive 为 false,这里不会重复停,也不干扰它的窗口还原动画时序。
        if playback?.engineIsActive == true {
            playback?.stopPlayback()
        }
        playback?.clearLastRequest()
        presentedPlayer = nil
        // 等 Stopped 上报后刷新；若之前的进度请求迟到，补发 Stopped 后再刷新一次。
        // 挂到 dismissFollowUpTask：快速退出/重进播放时 cancelPlaybackOpen 会取消旧收尾，
        // 不让 fire-and-forget 的刷新在旧会话上跑完。
        dismissFollowUpTask?.cancel()
        dismissFollowUpTask = Task { @MainActor [weak self] in
            await stopped?.value
            guard let self, !Task.isCancelled else { return }
            let lateReportRepair = self.playbackReporting?.lateReportRepairTask()
            await self.loadHome()
            guard !Task.isCancelled else { return }
            self.detailRefreshGeneration &+= 1
            guard let lateReportRepair else { return }
            let refreshGeneration = self.sessionGeneration
            self.lateReportRefreshTask?.cancel()
            self.lateReportRefreshTask = Task { @MainActor [weak self] in
                await lateReportRepair.value
                guard let self, !Task.isCancelled,
                      self.sessionGeneration == refreshGeneration else { return }
                await self.loadHome()
                guard !Task.isCancelled, self.sessionGeneration == refreshGeneration else { return }
                self.detailRefreshGeneration &+= 1
            }
        }
    }

    /// Hook this to `scenePhase == .background`. It immediately snapshots the
    /// current position instead of waiting for the next ten-second heartbeat.
    ///
    /// iOS 上还要在这里把播放切进「后台档」：进程靠 `UIBackgroundModes: audio` +
    /// `.playback` 会话活着继续出声，但后台没有 vsync，帧驱动得从 `CADisplayLink`
    /// 换到定时器（`setBackgroundAudioOnly(true)`），内核在这一档里挂起视频解码，
    /// 避开「解码会话跨挂起往返后第一包数据就炸」（AVERROR_UNKNOWN -1313558101）
    /// 那条只能手动重试的死路。详见 `PlaybackController.beginSystemSuspension`。
    @discardableResult
    func playbackDidEnterBackground() -> Task<Void, Never>? {
        let fileWrite = checkpointFileLibraryProgress()
        #if os(iOS)
        backgroundResumeIntent = playback?.beginSystemSuspension() ?? false
        #endif
        guard let report = playbackReporting?.reportBackgroundSnapshot() else { return fileWrite }
        if case .terminal = report {
            clearPlaybackSessionState()
        }
        let serverWrite = report.task
        return Task { await fileWrite?.value; await serverWrite.value }
    }

    /// Hook this to the foreground transition（`scenePhase == .active`）。
    ///
    /// 按离开前记下的意图把播放接回去：正常路径只需要**退出后台档**——内核在回前台
    /// 第一帧渲染 tick 里自行 flush 解码器 + 回关键帧恢复视频，不用重建任何东西。
    /// 只有内核确实没撑住（`.error` / `setupError`）才走一次**静默重建**——和用户点
    /// 「重试」是同一条路，只是不用他点。macOS 不挂起进程，这条路径整个是空转。
    func playbackDidEnterForeground() {
        #if os(iOS)
        guard let playback else { return }
        let action = Self.foregroundResumeAction(
            intentToResume: backgroundResumeIntent,
            state: playback.state.state,
            hasSetupError: playback.setupError != nil
        )
        backgroundResumeIntent = false
        // 三条分支都要经过它：内部把挂起时长记回账（open 看门狗按真正跑过的时长判超时）。
        let reusable = playback.endSystemSuspension(resumePlaying: action == .resume)
        switch action {
        case .none:
            break
        case .resume:
            // 退出后台档后，内核要在回前台的头几帧里 flush 解码器 + 回关键帧重建 VT
            // 会话，报错未必当场落地——盯一小段；连档位都没退成（内核已经不听使唤）
            // 就直接重建，不猜。
            if reusable {
                watchPlaybackAfterSystemResume()
            } else {
                recoverPlaybackAfterBackgroundFailure(reason: "resume-failed")
            }
        case .rebuild:
            recoverPlaybackAfterBackgroundFailure(reason: "foreground")
        }
        #endif
    }

    /// 回前台的动作决策（纯函数，便于单测）。
    private static let sharedLifecycleRules = OcpPlaybackFlow()

    enum ForegroundResumeAction: String, Equatable {
        /// 离开前没在播（用户自己按的暂停 / 本来就停在错误页）：什么都不做。
        case none
        /// 内核算健康：退出后台档接着播（没有后台档的内核则是解开那次暂停）。
        case resume
        /// 内核没撑过后台往返：按「重试」那条路重建后接着播。
        case rebuild
    }

    static func foregroundResumeAction(
        intentToResume: Bool,
        state: PlaybackState?,
        hasSetupError: Bool
    ) -> ForegroundResumeAction {
        if let rules = sharedLifecycleRules {
            let action = try? rules.foregroundAction(intentToResume: intentToResume,
                                                     state: state.map { String(describing: $0) },
                                                     hasSetupError: hasSetupError)
            return action.flatMap(ForegroundResumeAction.init(rawValue:)) ?? .none
        }
        guard intentToResume, let state else { return .none }
        if hasSetupError || state == .error { return .rebuild }
        switch state {
        case .paused, .ready, .playing:
            return .resume
        case .idle, .opening, .stopped, .closed, .error:
            return .none
        }
    }

    /// 回前台观察窗：250ms 一拍、盯 3 秒。
    private static let backgroundRecoveryWatchTick = Duration.milliseconds(250)
    private static let backgroundRecoveryWatchTicks = 12

    /// 挂起把内核弄坏的报错未必在 `play()` 当场落地——恢复后的第一包数据喂进
    /// `avcodec_send_packet` 才炸（用户截图那一刻）。所以在回前台后盯一小段：
    /// 一旦落进错误态就走一次静默重建，重建后仍然失败就按普通错误交给错误徽章，
    /// 不循环重试。
    private func watchPlaybackAfterSystemResume() {
        guard let requestID = presentedPlayer?.id else { return }
        backgroundRecoveryWatch?.cancel()
        backgroundRecoveryWatch = Task { @MainActor [weak self] in
            for _ in 0..<Self.backgroundRecoveryWatchTicks {
                do { try await Task.sleep(for: Self.backgroundRecoveryWatchTick) } catch { return }
                guard let self, !Task.isCancelled else { return }
                // 观察窗只认这一条请求：期间换片 / 退出播放器后，别人身上的错误与它无关。
                guard self.presentedPlayer?.id == requestID else { return }
                guard let playback = self.playback else { return }
                if playback.state.state == .error || playback.setupError != nil {
                    self.recoverPlaybackAfterBackgroundFailure(reason: "post-resume")
                    return
                }
            }
        }
    }

    /// 挂起往返把内核弄坏了：按用户点「重试」那条路静默重建，从当前位置接着播。
    ///
    /// `.error` 的引擎不可复用（内核 close 是终态，见 `PlaybackController.stopPlayback`
    /// 的注释），两条分支都得重建内核：Jellyfin 条目重走完整 `play()`（PlaybackInfo /
    /// Start 会话一起重来），本地文件 / 直连重开同一个请求（同一个 request id，
    /// 走 `open(request:)` 的「重开当前请求」分支换一台新引擎）。
    ///
    /// 位置直接取内核当前位置，**不走 `retryPlayback()` 的「≥30s 才算续播点」启发式**
    /// ——那条是给用户手动重试设计的（怕把刚开的片头当成续播点），系统往返里
    /// 位置退到 0 重来才是 bug。源没加载过（open 阶段就坏了）时位置不可信，
    /// 回落到请求上带的续播点。
    private func recoverPlaybackAfterBackgroundFailure(reason: String) {
        guard let request = presentedPlayer, let playback else { return }
        let item = nowPlayingItem ?? retryPlaybackItem
        let plan = Self.recoveryPlan(mode: "background", loading: false,
            hasPlayback: true, hasRequest: true, hasMediaItem: item != nil,
            hasLoadedSource: playback.hasLoadedSource,
            currentPositionSeconds: Double(playback.state.position.microseconds) / 1_000_000,
            requestResumeSeconds: request.resumeSeconds)
        guard plan.action == .reprepare || plan.action == .reopen else { return }
        let resumeSeconds = plan.resumeSeconds
        AppDiagnostics.logInfo("后台往返后自动重建播放", fields: [
            "reason": .string(reason),
            "title": .string(request.title),
            "resume_s": .double(resumeSeconds ?? -1),
        ])
        if plan.action == .reprepare, let item {
            play(item, resumeSeconds: resumeSeconds, assetID: request.fileLibraryIdentity?.assetID ?? retryPlaybackAssetID)
            return
        }
        // 本地 / 直连：盖 loading 层——重建期间不能让旧请求的错误徽章露着。
        let rebuilt = PlaybackRequest(
            id: request.id,
            title: request.title,
            uri: request.uri,
            authHeader: request.authHeader,
            headers: request.headers,
            fileLibraryIdentity: request.fileLibraryIdentity,
            resourceLifetime: request.resourceLifetime,
            resumeSeconds: resumeSeconds,
            securityScopedURL: request.securityScopedURL,
            sessionContext: request.sessionContext
        )
        playbackPreparation = .loading(title: request.title)
        presentedPlayer = rebuilt
        schedulePreparationDismiss(for: rebuilt)
        playback.open(request: rebuilt)
        restartDanmakuForCurrentPlayback()
    }

    /// Hook this to the platform's termination callback when available. The
    /// returned task lets a host with a termination grace period await Stopped.
    @discardableResult
    func playbackWillTerminate() -> Task<Void, Never>? {
        finishReporting()
    }

    /// 重试当前 Jellyfin 条目时重新走完整的 PlaybackInfo / Start 会话，
    /// 不复用旧请求的 UUID，避免旧引擎的异步资源串到新引擎。
    func retryPlayback() {
        let loading: Bool
        if case .loading = playbackPreparation { loading = true } else { loading = false }
        let item = nowPlayingItem ?? retryPlaybackItem
        let plan = Self.recoveryPlan(mode: "manual", loading: loading,
            hasPlayback: playback != nil, hasRequest: presentedPlayer != nil,
            hasMediaItem: item != nil, hasLoadedSource: playback?.hasLoadedSource ?? false,
            currentPositionSeconds: playback.map { Double($0.state.position.microseconds) / 1_000_000 },
            requestResumeSeconds: presentedPlayer?.resumeSeconds)
        switch plan.action {
        case .none, .reopen: return
        case .retryLast:
            playback?.retryLast()
            restartDanmakuForCurrentPlayback()
        case .reprepare:
            guard let item else { return }
            play(item, resumeSeconds: plan.resumeSeconds, assetID: presentedPlayer?.fileLibraryIdentity?.assetID ?? retryPlaybackAssetID)
        }
    }

    struct RecoveryPlan: Equatable {
        enum Action: String { case none, reprepare, reopen, retryLast }
        let action: Action
        let resumeSeconds: Double?
    }
    static func recoveryPlan(mode: String, loading: Bool, hasPlayback: Bool, hasRequest: Bool,
                             hasMediaItem: Bool, hasLoadedSource: Bool,
                             currentPositionSeconds: Double?, requestResumeSeconds: Double?) -> RecoveryPlan {
        if let rules = sharedLifecycleRules {
            guard let value = try? rules.recoveryPlan(mode: mode, loading: loading,
                hasPlayback: hasPlayback, hasRequest: hasRequest, hasMediaItem: hasMediaItem,
                hasLoadedSource: hasLoadedSource, currentPositionSeconds: currentPositionSeconds,
                requestResumeSeconds: requestResumeSeconds), let action = RecoveryPlan.Action(rawValue: value.action) else {
                return RecoveryPlan(action: .none, resumeSeconds: nil)
            }
            return RecoveryPlan(action: action, resumeSeconds: value.resumeSeconds)
        }
        if mode == "manual" {
            guard !loading else { return RecoveryPlan(action: .none, resumeSeconds: nil) }
            guard hasMediaItem else { return RecoveryPlan(action: .retryLast, resumeSeconds: nil) }
            return RecoveryPlan(action: .reprepare, resumeSeconds: currentPositionSeconds.flatMap { $0 >= 30 ? $0 : nil } ?? requestResumeSeconds)
        }
        guard mode == "background", hasPlayback, hasRequest else { return RecoveryPlan(action: .none, resumeSeconds: nil) }
        return RecoveryPlan(action: hasMediaItem ? .reprepare : .reopen,
            resumeSeconds: hasLoadedSource ? currentPositionSeconds : requestResumeSeconds)
    }

    // MARK: - 播放会话附属任务（M2）

    func startReporting(
        item: MediaItem,
        resumeSeconds: Double?,
        request: PlaybackRequest
    ) {
        nextEpisode = nil
        guard let server, let context = request.sessionContext,
              let playbackReporting else { return }
        let identity = ActivePlaybackIdentity(
            sessionGeneration: sessionGeneration,
            itemID: item.id,
            requestID: request.id
        )
        activePlaybackIdentity = identity
        resolveNextEpisode(after: item, identity: identity)
        loadExternalSubtitles(for: item, identity: identity, request: request)
        playbackReporting.start(
            reporter: server,
            context: context,
            requestID: request.id,
            resumeSeconds: resumeSeconds,
            profileID: server.profile.id,
            onStoppedConfirmed: metadata.makePlaybackProgressConfirmer()
        ) { [weak self] event in
            guard let self, self.activePlaybackIdentity == identity,
                  event.requestID == identity.requestID else { return }
            self.activePlaybackIdentity = nil
            if event.reachedEnd {
                if let next = self.nextEpisode {
                    self.play(next, resumeSeconds: 0)
                } else {
                    self.dismissPlayer()
                }
                // 自然看完：向 Bangumi 标记本集已看（尽力而为，失败不打断连播）。
                self.markWatchedOnBangumi(for: item)
            }
        }
    }

    /// 播放到尾后，把这一集对应的 Bangumi 章节标记为「看过」。
    ///
    /// 只在「有关联 + 已登录」时生效：按 Jellyfin 集号（episodeNumber）匹配
    /// Bangumi 章节 sort，找不到精确匹配就不动。失败静默，错误进诊断日志。
    /// ⚠️ 每个提前返回都要留日志：这条链路全是静默 return，出问题时没有
    /// 任何线索（此前整份日志里成功/失败记录都是 0 条）。
    func markWatchedOnBangumi(for item: MediaItem) {
        // 集成停用（设置页「启用 Bangumi」关闭）时连日志都不发网络：第一个闸。
        // 用带默认值的读取：这个开关的默认值是 true 但从不落盘（Toggle 只写拨过的
        // 值），`bool(forKey:)` 对从未拨过的人返回 false，会把「默认开」误判成停用
        // ——全新安装的播放结束自动标记会永久静默关闭（review-20260914 P1-2）。
        guard UserDefaults.standard.bool(forKey: SettingsKeys.bangumiEnabled, default: true) else {
            BangumiDiagnostics.log("播放结束未标记：Bangumi 集成已停用")
            return
        }
        guard item.kind == .episode, let episodeNumber = item.episodeNumber else {
            let itemID = item.id
            BangumiDiagnostics.log("播放结束未标记：不是单集 item=\(itemID)")
            return
        }
        guard bangumi.isAuthenticated else {
            BangumiDiagnostics.log("播放结束未标记：Bangumi 未登录")
            return
        }
        let subjectID = (item.seasonID.flatMap { BangumiMatcher.linkedSubjectID(forJellyfinItemID: $0) })
            ?? (item.seriesID.flatMap { BangumiMatcher.linkedSubjectID(forJellyfinItemID: $0) })
            ?? BangumiMatcher.linkedSubjectID(forJellyfinItemID: item.id)
        guard let subjectID else {
            let desc = item.seasonID ?? item.seriesID ?? item.id
            BangumiDiagnostics.log("播放结束未标记：条目未关联 jellyfin=\(desc)")
            return
        }
        // 会话代次快照：这里是**唯一**没有守卫的异步写（对照 startReporting /
        // resolveNextEpisode 都带 generation）。不加的话，换服务器 / 登出之后这条
        // 迟到的任务仍会往**旧服务器**的 Bangumi 条目上 PATCH「看过」——用户看到的
        // 是"没播过的番莫名其妙被标了"。每个 await 之后都要重新确认。
        let generation = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // 关联过但从没打开过详情页时本地是空的，先补齐再匹配。
                try await self.bangumi.context.ensureSubjectLoaded(subjectID)
                guard generation == self.sessionGeneration else { return }
                let episodes = try await self.bangumi.context.fetchEpisodes(subjectId: subjectID)
                guard generation == self.sessionGeneration else { return }
                // 精确匹配主篇集号。sort 是 Float（特典可能是 12.5），只认整数集号相等的，
                // 匹配不上就不动——宁可不标，也不要标错集。
                let targetSort = Float(episodeNumber)
                func isMainEpisode(_ episode: BangumiEpisodeDTO) -> Bool {
                    episode.type == .main && episode.sort == targetSort
                }
                let matched = episodes.first(where: isMainEpisode)
                guard let episode = matched else {
                    BangumiDiagnostics.log(
                        "播放结束未标记：集号匹配不上 subject=\(subjectID) ep=\(episodeNumber)")
                    return
                }
                let alreadyWatched = episode.collectionTypeEnum == .collect
                guard !alreadyWatched else {
                    let episodeID = episode.id
                    BangumiDiagnostics.log(
                        "播放结束未标记：本集已是看过 subject=\(subjectID) ep=\(episodeID)")
                    return
                }
                // 条目不在看时先推为在看已下沉到 updateEpisodeCollection（标看过自动前置）。
                try await self.bangumi.context.updateEpisodeCollection(
                    episodeId: episode.id, type: .collect)
                let episodeID = episode.id
                BangumiDiagnostics.log(
                    "播放结束已标记 Bangumi subject=\(subjectID) episode=\(episodeID)")
                guard generation == self.sessionGeneration else { return }
                // 服务端对条目状态的连带推进（看完最后一集 → 在看变看过）本地猜不了，
                // 回读对齐并让进度页列表/计数立刻刷新。
                await self.bangumi.context.refreshSubjectAfterProgressChange(subjectID)
            } catch {
                BangumiDiagnostics.log("播放结束标记 Bangumi 已看失败 error=\(error)", level: .warning)
            }
        }
    }

    /// 换片 / 退出播放器：停止上报并固定原租户的末次进度，返回同时等待两者落库的收尾任务。
    @discardableResult
    func finishReporting() -> Task<Void, Never>? {
        let fileWrite = finishFileLibraryProgress()
        let localWrite = playback?.finishLocalViewingRecord()
        // 退出 / 换片时把这一刻的进度写回媒体数据面：首页 rail 与详情页立刻一致，
        // 离线缓存也不必等下一次服务端刷新。服务端上报仍由 playbackReporting 负责。
        let item = nowPlayingItem
        let position = playback.map { Double($0.state.position.microseconds) / 1_000_000 } ?? 0
        let duration = playback.map { Double($0.state.duration.microseconds) / 1_000_000 }
        let write: Task<Void, Never>?
        if let item, position > 0 {
            write = metadata.finishPlaybackProgress(
                item: item, positionSeconds: position, durationSeconds: duration)
        } else {
            // 重复收尾也要等先前已排队的本地写回；不再生成第二份进度记录。
            write = metadata.pendingPlaybackProgressWrite
        }
        clearPlaybackSessionState()
        let stopped = playbackReporting?.stop()
        if write == nil && stopped == nil && fileWrite == nil { return localWrite }
        return Task {
            await fileWrite?.value
            await localWrite?.value
            await write?.value
            await stopped?.value
        }
    }

    func clearPlaybackSessionState() {
        nextEpisodeTask?.cancel()
        nextEpisodeTask = nil
        externalSubtitleTask?.cancel()
        externalSubtitleTask = nil
        nextEpisode = nil
        nowPlayingItem = nil
        activePlaybackIdentity = nil
    }

    /// 连播窗口大小：当前集 + 往后几条。留出余量是为了跳过夹在正片之间的特典，
    /// 又远小于整部剧的集数。
    static let nextEpisodeWindow = PlaybackPreparationWorkflow.nextEpisodeWindow

    func resolveNextEpisode(after item: MediaItem, identity: ActivePlaybackIdentity) {
        guard item.kind == .episode, let seriesID = item.seriesID, let server else { return }
        // 第 0 季是特典/花絮：看完特典就该停，让用户自己选下一步，不自动连播。
        guard item.seasonNumber != 0 else { return }
        nextEpisodeTask?.cancel()
        nextEpisodeTask = Task { [weak self] in
            let next: MediaItem?
            do {
                next = try await PlaybackPreparationWorkflow.nextEpisode(after: item, server: server,
                    coreClient: self?.playbackFlow?.client)
            } catch is CancellationError {
                return
            } catch {
                // 拉不到连播窗口不该让播放出错，但静默吞掉的话「看完这集不连播」
                // 没有任何排查线索。
                AppDiagnostics.logWarning("拉取连播窗口失败 series=\(seriesID) after=\(item.id) error=\(error)")
                return
            }
            guard let self else { return }
            guard !Task.isCancelled,
                  self.activePlaybackIdentity == identity else { return }
            self.nextEpisode = next
        }
    }

    /// 拼一条 Jellyfin 侧车字幕的菜单显示名：优先用标题，没有就语言兜底
    /// （"zh" 这类代码转成可读语言名）。和 `ExternalSubtitle.title` 一起喂给
    /// `addExternalSubtitle(fileURL:name:for:)`，内核不带这些元数据。
    static func subtitleDisplayName(for subtitle: ExternalSubtitle) -> String {
        if let title = subtitle.title, !title.isEmpty { return title }
        if let language = subtitle.language, !language.isEmpty {
            return language.lowercased()
        }
        return subtitle.codec.uppercased()
    }

    /// 侧车字幕的**有界并发**下载（`P2-33`）。
    ///
    /// ## 为什么要它
    ///
    /// 原实现是 `for subtitle in subtitles { try await downloadSubtitle(...) }` ——
    /// **N 条字幕 = N 个串行网络往返**。局域网单次往返几十毫秒、跨网几百毫秒，
    /// 一集挂 4–8 条字幕（zh-Hans / zh-Hant / en / ja …）时首屏要多等好几百毫秒，
    /// 而且这段时间里字幕菜单是空的。
    ///
    /// 现在并发取（默认 4 路），**但返回数组严格按入参顺序** ——
    /// 挂载顺序决定内核里的轨道序号，乱序会让「字幕 N」在菜单里对不上，
    /// 而且用户上次选的那条（按 id 记住的偏好）会指到别的语言上。
    ///
    /// ## 语义
    ///
    /// - **顺序**：`files[i]` 一定对应 `subtitles[i]`（失败的格子是 nil）。
    /// - **失败隔离**：某条下载失败只让那一格是 nil，不影响其它条。
    /// - **取消**：父任务取消后不再派发新任务，已在飞的会自己抛错；返回时
    ///   `Task.isCancelled` 为真，调用方据此提前收尾。
    ///
    /// - Parameters:
    ///   - subtitles: 待下载的侧车字幕。
    ///   - limit: 并发上限（至少 1）。
    ///   - download: 单条下载动作（生产里是 `server.downloadSubtitle`，测试注入桩）。
    /// 侧车字幕的**默认并发上限**。
    ///
    /// 提到命名常量是审查建议：第一版把 `4` 写死在默认参数里，而**7 条用例全都
    /// 显式传 `limit:`**，默认值一次都没被执行过 —— 把它改成 1（生产等价串行）
    /// 测试仍全绿。现在这个常量有自己的断言。
    static let externalSubtitleConcurrency = 4

    static func downloadExternalSubtitles<Element: Sendable>(
        _ subtitles: [Element],
        limit: Int = AppModel.externalSubtitleConcurrency,
        download: @escaping @Sendable (Element) async throws -> URL
    ) async -> [URL?] {
        var files = [URL?](repeating: nil, count: subtitles.count)
        guard !subtitles.isEmpty else { return files }
        let width = min(max(1, limit), subtitles.count)

        await withTaskGroup(of: (index: Int, file: URL?).self) { group in
            var next = 0
            // 先填满窗口。
            while next < width {
                let index = next
                let subtitle = subtitles[index]
                group.addTask {
                    guard !Task.isCancelled else { return (index, nil) }
                    return (index, try? await download(subtitle))
                }
                next += 1
            }
            // 每完成一个就补一个，维持窗口宽度（有界并发）。
            for await result in group {
                files[result.index] = result.file
                // 取消后不再派发新的：已取消的任务继续拉字幕没有意义。
                if next < subtitles.count, !Task.isCancelled {
                    let index = next
                    let subtitle = subtitles[index]
                    group.addTask {
                        guard !Task.isCancelled else { return (index, nil) }
                        return (index, try? await download(subtitle))
                    }
                    next += 1
                }
            }
        }
        return files
    }

    /// Jellyfin 侧车字幕（`.zh.srt` 这类不在容器里的）：列出 → 逐条下载 → 喂给内核。
    /// 整批装载结束后按偏好校正一次字幕选择（见 `endExternalSubtitleBatch`）。
    func loadExternalSubtitles(
        for item: MediaItem,
        identity: ActivePlaybackIdentity,
        request: PlaybackRequest
    ) {
        guard let server else { return }
        let itemID = item.id
        externalSubtitleTask?.cancel()
        externalSubtitleTask = Task { [weak self] in
            let subtitles: [ExternalSubtitle]
            do {
                subtitles = try await server.externalSubtitles(itemID: itemID, mediaSourceID: request.sessionContext?.mediaSourceID)
            } catch is CancellationError {
                return
            } catch {
                // 列不出侧车字幕只是「没字幕可挂」，但不该静默——断网/服务端异常时
                // 用户看到的是「没字幕」，得有日志能区分。
                AppDiagnostics.logWarning("列出外挂字幕失败 item=\(itemID) error=\(error)")
                return
            }
            guard !subtitles.isEmpty, let self else { return }
            // 解析期间用户已换片 → 丢弃，避免字幕串台
            guard !Task.isCancelled,
                  self.activePlaybackIdentity == identity,
                  let playback = self.playback,
                  let source = await playback.waitUntilSourceReady(for: request.id)
            else { return }
            // 批次闸门：逐条 `addExternalSubtitle` 都会刷轨道列表，实时校正会让
            // 「繁體先下完、简体后下完」在这里连着切两次字幕轨。整批只校正一次。
            // 用 `defer` 收尾：循环里有多处提前 return（取消 / 换片 / 单条失败），
            // 少关一次 flag 就是这一整片再也不按偏好选字幕。
            guard !Task.isCancelled, self.activePlaybackIdentity == identity,
                  let batchID = playback.beginExternalSubtitleBatch(for: source) else { return }
            defer { playback.endExternalSubtitleBatch(for: source, batchID: batchID) }
            // `P2-33`：**并发取、串行挂**。
            //
            // 原实现逐条 `await`，N 条字幕 = N 个串行往返。现在默认 4 路并发，
            // 但返回数组仍按入参顺序 —— 挂载顺序决定内核轨道序号，也决定
            // 「上次选的字幕（按 id 记的偏好）」指向哪一条，乱了就会选错语言。
            //
            // 日志放在闭包里而不是循环里：单条的失败原因（`error`）只有这里拿得到，
            // 而结果数组里失败只有 nil。
            let files = await Self.downloadExternalSubtitles(subtitles) { subtitle in
                do {
                    return try await server.downloadSubtitle(subtitle)
                } catch {
                    // **取消不是故障**（与 `EmbySession` 的口径一致）：换片 / 关播放器时
                    // 在飞的那几条会一起被取消，若照样打 warning，一次换片就会刷出
                    // 等于并发数的「下载外挂字幕失败」——噪音，而且会把真正的失败淹掉。
                    //
                    // ⚠️ 第一版这里只有 catch-all，审查实测一次取消打 **4 条** warning
                    // （等于在飞数）；改成用仓库已有的 `CancellationClassifier` 区分。
                    if CancellationClassifier.isCancellation(error) {
                        throw error   // 让它变成 nil，由调用方按「跳过」处理
                    }
                    // 单条下载失败跳过下一条，但留日志——静默的话用户只看到
                    // 「明明有字幕却挂不上」。
                    AppDiagnostics.logWarning(
                        "下载外挂字幕失败 item=\(itemID) track=\(subtitle.index) error=\(error)")
                    throw error
                }
            }
            guard !Task.isCancelled,
                  self.activePlaybackIdentity == identity else { return }
            // 挂载仍**严格按原数组顺序**串行执行。
            for (subtitle, file) in zip(subtitles, files) {
                guard !Task.isCancelled else { return }
                guard let file else { continue }   // 失败已在闭包里记过日志
                // 下载的字幕进了受管目录：捎带触发一次限额维护（日定时器也会兜底）。
                AppDiagnostics.requestStorageMaintenance()
                // 名字和语言都喂过去：内核不带这些元数据，靠 App 层映射在菜单里显示。
                let name = Self.subtitleDisplayName(for: subtitle)
                guard playback.addExternalSubtitle(fileURL: file, name: name, for: source) else { return }
            }
        }
    }
}

