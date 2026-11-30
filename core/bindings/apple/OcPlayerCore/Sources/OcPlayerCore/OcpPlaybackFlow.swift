import Foundation

/// Owns a request chain independently of native decoder lifetime.
public final class OcpPlaybackFlow: @unchecked Sendable {
    public struct Attempt: Decodable, Sendable {
        public let sourceId: String?
        public let kind: String
    }
    public struct Snapshot: Decodable, Sendable {
        public let playbackRequestId: String?
        public let sourceId: String?
        public let active: Bool
        public let generation: UInt64
        public let failoverCount: Int
        public let attempts: [Attempt]
        public let pendingSourceId: String?
    }
    public struct Decision: Decodable, Sendable {
        public let action: String
        public let reason: String
        public let snapshot: Snapshot
    }
    public struct Classification: Decodable, Sendable {
        public let kind: String
        public let isRetryable: Bool
        public let allowsSourceFailover: Bool
    }
    public struct Capabilities: Decodable, Sendable {
        public let isRetryable: Bool
        public let allowsSourceFailover: Bool
        public let maximumSourceFailovers: Int
    }
    public struct ReportDecision: Decodable, Sendable {
        public let action: String
        public let ticks: UInt64
        public let reportedPause: Bool
        public let reachedEnd: Bool
        public init(action: String, ticks: UInt64, reportedPause: Bool, reachedEnd: Bool) {
            self.action = action
            self.ticks = ticks
            self.reportedPause = reportedPause
            self.reachedEnd = reachedEnd
        }
    }
    public func reportStep(state: String, positionSeconds: Double, durationSeconds: Double,
                           sourceOpenFailed: Bool, mode: String, ticks: UInt64,
                           reportedPause: Bool, everyTicks: Int) throws -> ReportDecision {
        try call("reportStep", ["snapshot": ["state": state, "positionSeconds": positionSeconds,
                                           "durationSeconds": durationSeconds, "sourceOpenFailed": sourceOpenFailed],
                                "mode": mode, "ticks": ticks, "reportedPause": reportedPause,
                                "everyTicks": everyTicks], as: ReportDecision.self)
    }
    public struct RecoveryPlan: Decodable, Sendable {
        public let action: String
        public let resumeSeconds: Double?
    }
    public func recoveryPlan(mode: String, loading: Bool, hasPlayback: Bool, hasRequest: Bool,
                             hasMediaItem: Bool, hasLoadedSource: Bool,
                             currentPositionSeconds: Double?, requestResumeSeconds: Double?) throws -> RecoveryPlan {
        let response = try client.call("playbackFlow.recoveryPlan", arguments: [
            "mode":mode, "loading":loading, "hasPlayback":hasPlayback, "hasRequest":hasRequest,
            "hasMediaItem":hasMediaItem, "hasLoadedSource":hasLoadedSource,
            "currentPositionSeconds":currentPositionSeconds as Any, "requestResumeSeconds":requestResumeSeconds as Any])
        guard response.ok else { throw OcpCoreError(message: response.message) }
        return try response.decodeData(RecoveryPlan.self)
    }
    public func foregroundAction(intentToResume: Bool, state: String?, hasSetupError: Bool) throws -> String {
        struct Result: Decodable { let action: String }
        let response = try client.call("playbackEvents.foreground", arguments: ["intentToResume": intentToResume, "state": state as Any, "hasSetupError": hasSetupError])
        guard response.ok else { throw OcpCoreError(message: response.message) }
        return try response.decodeData(Result.self).action
    }
    public func staleTailIO(message: String?, positionSeconds: Double, durationSeconds: Double) throws -> Bool {
        struct Result: Decodable { let matches: Bool }
        let response = try client.call("playbackEvents.staleTailIO", arguments: ["message": message as Any, "positionSeconds": positionSeconds, "durationSeconds": durationSeconds])
        guard response.ok else { throw OcpCoreError(message: response.message) }
        return try response.decodeData(Result.self).matches
    }
    private struct Adoption: Decodable { let accepted: Bool; let snapshot: Snapshot }
    public let client: OcpCoreClient
    private let snapshotLock = NSLock()
    private var _snapshot: Snapshot
    public var snapshot: Snapshot { snapshotLock.withLock { _snapshot } }

    public init?(client: OcpCoreClient? = nil, libraryPath: String? = nil) {
        guard OcpCoreFeature.isEnabled else { return nil }
        do {
            self.client = try client ?? OcpCoreClient(libraryPath: libraryPath)
            let response = try self.client.call("playbackFlow.snapshot")
            guard response.ok else { return nil }
            _snapshot = try response.decodeData(Snapshot.self)
        } catch { return nil }
    }
    public func begin(requestID: String, sourceID: String?, alternates: [[String: Any]]) throws {
        let latest = try call("begin", ["playbackRequestId": requestID, "sourceId": sourceID as Any, "alternates": alternates], as: Snapshot.self)
        snapshotLock.withLock { _snapshot = latest }
    }
    public func invalidate() throws {
        let latest = try call("invalidate", as: Snapshot.self)
        snapshotLock.withLock { _snapshot = latest }
    }
    public func failed(requestID: String, kind: String, hasItem: Bool) throws -> Decision {
        let decision = try call("failed", ["playbackRequestId": requestID, "kind": kind, "hasItem": hasItem], as: Decision.self)
        snapshotLock.withLock { _snapshot = decision.snapshot }
        return decision
    }
    public func adopt(fromRequestID: String, generation: UInt64, requestID: String, sourceID: String) throws -> Bool {
        let adoption = try call("adopt", ["fromPlaybackRequestId": fromRequestID, "generation": generation, "playbackRequestId": requestID, "sourceId": sourceID], as: Adoption.self)
        snapshotLock.withLock { _snapshot = adoption.snapshot }
        return adoption.accepted
    }
    public func classify(message: String) throws -> Classification { try call("classify", ["message": message], as: Classification.self) }
    public func capabilities(kind: String) throws -> Capabilities { try call("capabilities", ["kind": kind], as: Capabilities.self) }
    private func call<T: Decodable>(_ suffix: String, _ args: [String: Any] = [:], as type: T.Type) throws -> T {
        let response = try client.call("playbackFlow." + suffix, arguments: args)
        guard response.ok else { throw OcpCoreError(message: response.message) }
        return try response.decodeData(type)
    }
}
