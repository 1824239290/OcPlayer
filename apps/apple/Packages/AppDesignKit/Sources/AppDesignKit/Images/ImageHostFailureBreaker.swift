import Foundation

/// 按 host 记录连续网络失败；达到阈值后冷却，冷却后只放行一个半开探针。
///
/// 只记录真正尝试过网络后的结果。内存 / blob 命中不经过这里，也不会误复位故障计数。
public final class ImageHostFailureBreaker: @unchecked Sendable {
    public struct OpenCircuit: LocalizedError, Equatable {
        public let host: String

        public init(host: String) {
            self.host = host
        }

        public var errorDescription: String? {
            "图片宿主 \(host) 暂时熔断，等待冷却后重试"
        }
    }

    public enum Admission: Equatable, Sendable {
        /// 宿主正常，直接放行。
        case allowed
        /// 冷却已到且赢得唯一的半开探针位。
        case probe
        /// 冷却已到但已有另一条半开探针在途；调用方可等待该探针出结论后再重判，避免并发误杀。
        case waitForProbe
        /// 仍在冷却期内，立刻短路失败。
        case openCircuit
    }

    struct HostSnapshot: Equatable {
        var consecutiveFailures: Int
        var isOpen: Bool
        var probeInFlight: Bool
        var cooldownRemaining: TimeInterval
    }

    private struct HostState {
        var consecutiveFailures = 0
        var openedAt: Date?
        var probeInFlight = false
    }

    private final class WaiterSlot: @unchecked Sendable {
        var continuation: CheckedContinuation<Void, Never>?
        var settled = false
    }

    private let failureThreshold: Int
    private let cooldown: TimeInterval
    private let lock = NSLock()
    private var states: [String: HostState] = [:]
    private var probeWaiters: [String: [UUID: WaiterSlot]] = [:]

    public init(failureThreshold: Int = 3, cooldown: TimeInterval = 30) {
        self.failureThreshold = max(1, failureThreshold)
        self.cooldown = max(0, cooldown)
    }

    /// 宿主是否正处于熔断打开态（无论冷却是否已到期）。供低优先级后台刷新让路，避免抢占半开探针位。
    public func isOpen(for url: URL) -> Bool {
        guard let host = Self.hostKey(for: url) else { return false }
        return lock.withLock {
            states[host]?.openedAt != nil
        }
    }

    /// 网络前申请准入结论：区分「直接放行」「赢得探针」「等待在途探针」「冷却中短路」。
    public func admitRequest(for url: URL, at now: Date = Date()) -> Admission {
        guard let host = Self.hostKey(for: url) else { return .allowed }
        return lock.withLock {
            guard var state = states[host], let openedAt = state.openedAt else {
                return .allowed
            }
            let remaining = cooldown - now.timeIntervalSince(openedAt)
            guard remaining <= 0 else { return .openCircuit }
            guard !state.probeInFlight else { return .waitForProbe }
            state.probeInFlight = true
            states[host] = state
            return .probe
        }
    }

    /// 网络前申请许可。冷却到期后的首个请求是半开探针，其余请求等探针结果。
    public func shouldAllowRequest(for url: URL, at now: Date = Date()) -> Bool {
        switch admitRequest(for: url, at: now) {
        case .allowed, .probe: return true
        case .waitForProbe, .openCircuit: return false
        }
    }

    /// 等待当前在途的半开探针出结论（成功 / 失败 / 被取消 / 外部复位）；若探针已结束或任务取消则立即返回。
    public func waitForProbeResolution(for url: URL) async {
        guard let host = Self.hostKey(for: url) else { return }
        let waiterID = UUID()
        let slot = WaiterSlot()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResumeImmediately: Bool = lock.withLock {
                    guard !slot.settled, states[host]?.probeInFlight == true else {
                        slot.settled = true
                        return true
                    }
                    slot.continuation = continuation
                    probeWaiters[host, default: [:]][waiterID] = slot
                    return false
                }
                if shouldResumeImmediately {
                    continuation.resume()
                }
            }
        } onCancel: {
            let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
                guard !slot.settled else { return nil }
                slot.settled = true
                let cont = slot.continuation
                slot.continuation = nil
                if probeWaiters[host]?.removeValue(forKey: waiterID) != nil,
                   probeWaiters[host]?.isEmpty == true {
                    probeWaiters.removeValue(forKey: host)
                }
                return cont
            }
            continuation?.resume()
        }
    }

    /// 一次真正的网络失败。半开失败会重新开始完整冷却窗口，并唤醒等待该探针的并发请求立刻走短路。
    public func recordFailure(for url: URL, at now: Date = Date()) {
        guard let host = Self.hostKey(for: url) else { return }
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            var state = states[host] ?? HostState()
            if state.openedAt != nil {
                // 也包括打开前已在途、打开后才完成的失败：冷却应从最新故障算起。
                state.consecutiveFailures = max(failureThreshold, state.consecutiveFailures + 1)
                state.openedAt = now
                state.probeInFlight = false
            } else {
                state.consecutiveFailures += 1
                if state.consecutiveFailures >= failureThreshold {
                    state.openedAt = now
                    state.probeInFlight = false
                }
            }
            states[host] = state
            return drainProbeWaitersLocked(for: host)
        }
        waiters.forEach { $0.resume() }
    }

    /// 任意真实网络成功都证明 host 已恢复，连续计数与半开状态一起复位。
    /// - Returns: 此前该 host 是否存在失败记录或熔断状态（用于上层触发失败视图重试）。
    @discardableResult
    public func recordSuccess(for url: URL) -> Bool {
        resetHost(for: url)
    }

    /// 外部信号（例如同宿主的媒体 API 刷新成功）确认宿主可达时立即复位熔断与失败计数，
    /// 并唤醒所有等待半开探针的并发图片请求。
    /// - Returns: 此前该 host 是否存在失败记录或熔断状态。
    @discardableResult
    public func resetHost(for url: URL) -> Bool {
        guard let host = Self.hostKey(for: url) else { return false }
        let (hadFailure, waiters): (Bool, [CheckedContinuation<Void, Never>]) = lock.withLock {
            let previous = states.removeValue(forKey: host)
            let waiters = drainProbeWaitersLocked(for: host)
            return (previous != nil, waiters)
        }
        waiters.forEach { $0.resume() }
        return hadFailure
    }

    /// 半开探针**没有结论**（请求被取消 / 视图走掉）：只释放探针位，不动冷却起点，
    /// 同时唤醒等待中的请求由其中一条接手成为新的半开探针。
    ///
    /// 为什么必须有这一条：`admitRequest` 在冷却到期时会把 `probeInFlight`
    /// 置位，只有「成功」或「失败」才会清掉它。而图被取消是滚动时的常态——若探针
    /// 恰好命中一次取消，host 就会永久停在「冷却已过、但探针在途」的状态，
    /// 之后**所有**请求都被拒，比不熔断更糟（用户看到整墙永久占位）。
    public func releaseProbe(for url: URL) {
        guard let host = Self.hostKey(for: url) else { return }
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard var state = states[host], state.openedAt != nil else {
                return drainProbeWaitersLocked(for: host)
            }
            state.probeInFlight = false
            states[host] = state
            return drainProbeWaitersLocked(for: host)
        }
        waiters.forEach { $0.resume() }
    }

    private func drainProbeWaitersLocked(for host: String) -> [CheckedContinuation<Void, Never>] {
        guard let slots = probeWaiters.removeValue(forKey: host) else { return [] }
        var continuations: [CheckedContinuation<Void, Never>] = []
        continuations.reserveCapacity(slots.count)
        for slot in slots.values {
            guard !slot.settled else { continue }
            slot.settled = true
            if let cont = slot.continuation {
                slot.continuation = nil
                continuations.append(cont)
            }
        }
        return continuations
    }

    func snapshot(for url: URL, at now: Date = Date()) -> HostSnapshot {
        guard let host = Self.hostKey(for: url) else {
            return HostSnapshot(
                consecutiveFailures: 0,
                isOpen: false,
                probeInFlight: false,
                cooldownRemaining: 0
            )
        }
        return lock.withLock {
            guard let state = states[host] else {
                return HostSnapshot(
                    consecutiveFailures: 0,
                    isOpen: false,
                    probeInFlight: false,
                    cooldownRemaining: 0
                )
            }
            let remaining = state.openedAt.map {
                max(0, cooldown - now.timeIntervalSince($0))
            } ?? 0
            return HostSnapshot(
                consecutiveFailures: state.consecutiveFailures,
                isOpen: state.openedAt != nil,
                probeInFlight: state.probeInFlight,
                cooldownRemaining: remaining
            )
        }
    }

    static func hostKey(for url: URL) -> String? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return host
    }
}
