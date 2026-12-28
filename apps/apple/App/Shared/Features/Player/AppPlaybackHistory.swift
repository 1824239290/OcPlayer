import CoreModel
import CryptoKit
import DiagnosticsKit
import Foundation
import JellyfinKit
import PlaybackKit

/// One session's cumulative real viewing time on one local calendar day.
/// This archive never writes a server/Bangumi completed flag or stores a stream URL/token.
struct AppPlaybackRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var sourceID: String
    var item: MediaItem
    var day: Date
    var watchedAt: Date
    var seconds: Double
    /// 对应条目已在媒体服务器或文件库确认删除（保留历史流水账，UI 显示「已删除」角标且不再跳详情 404）。
    var isDeleted: Bool = false

    private enum CodingKeys: String, CodingKey {
        case id, sourceID, item, day, watchedAt, seconds, isDeleted
    }

    init(
        id: String,
        sourceID: String,
        item: MediaItem,
        day: Date,
        watchedAt: Date,
        seconds: Double,
        isDeleted: Bool = false
    ) {
        self.id = id
        self.sourceID = sourceID
        self.item = item
        self.day = day
        self.watchedAt = watchedAt
        self.seconds = seconds
        self.isDeleted = isDeleted
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        sourceID = try c.decode(String.self, forKey: .sourceID)
        item = try c.decode(MediaItem.self, forKey: .item)
        day = try c.decode(Date.self, forKey: .day)
        watchedAt = try c.decode(Date.self, forKey: .watchedAt)
        seconds = try c.decode(Double.self, forKey: .seconds)
        isDeleted = try c.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
    }
}

actor AppPlaybackHistoryStore {
    static let shared = AppPlaybackHistoryStore()
    static let localSourceID = "local"
    static let changed = Notification.Name("OcPlayer.AppPlaybackHistoryChanged")
    /// 本地观看记录保留上限（180 天，与 `ServerViewingHistoryStore.retentionDays` 同口径），
    /// 避免历史快照无限累积。
    static let retentionDays = ServerViewingHistoryStore.retentionDays
    private let directory: URL
    private let nowProvider: @Sendable () -> Date

    init(
        directory: URL = OcPlayerStorage.directory("ViewingHistory"),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.directory = directory
        self.nowProvider = now
    }

    static func retentionCutoff(now: Date = Date(), calendar: Calendar = .current) -> Date {
        ServerViewingHistoryStore.retentionCutoff(now: now, calendar: calendar)
    }

    private func url(_ sourceID: String) -> URL {
        let digest = SHA256.hash(data: Data(sourceID.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "app-\(digest).json")
    }

    func read(sourceID: String, now: Date? = nil, calendar: Calendar = .current) throws -> [AppPlaybackRecord] {
        let path = url(sourceID)
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        let records = try JSONDecoder().decode([AppPlaybackRecord].self, from: Data(contentsOf: path))
        guard records.allSatisfy({ $0.sourceID == sourceID && $0.seconds.isFinite && $0.seconds > 0 }) else {
            throw ServerViewingHistoryError.invalidArchive
        }
        let cutoff = Self.retentionCutoff(now: now ?? nowProvider(), calendar: calendar)
        let active = records.filter { $0.watchedAt >= cutoff }
        if active.count < records.count {
            // 读路径顺手清理已过期记录，避免长期不写入时旧记录一直留在磁盘。
            try? persist(active, for: sourceID)
        }
        return active
    }

    /// Cumulative upserts survive repeated/out-of-order checkpoints without double counting.
    func save(_ record: AppPlaybackRecord, now: Date? = nil, calendar: Calendar = .current) throws {
        guard record.seconds.isFinite, record.seconds > 0 else { return }
        let effectiveNow = now ?? nowProvider()
        let cutoff = Self.retentionCutoff(now: effectiveNow, calendar: calendar)
        guard record.watchedAt >= cutoff else { return }
        var records = try read(sourceID: record.sourceID, now: effectiveNow, calendar: calendar)
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            guard record.seconds >= records[index].seconds else { return }
            records[index] = record
        } else {
            records.append(record)
        }
        records.sort { $0.watchedAt > $1.watchedAt }
        try persist(records, for: record.sourceID)
    }

    /// 将同一来源下已确认删除的条目（及其所属剧集的各集历史）标记为 `isDeleted = true`。
    /// 保留原有观看时长统计，仅在 UI 标注「已删除」并禁用跳进 404 详情。
    @discardableResult
    func markDeleted(
        sourceID: String,
        itemID: String,
        now: Date? = nil,
        calendar: Calendar = .current
    ) throws -> Bool {
        guard !itemID.isEmpty else { return false }
        let effectiveNow = now ?? nowProvider()
        var records = try read(sourceID: sourceID, now: effectiveNow, calendar: calendar)
        var changed = false
        for index in records.indices {
            guard !records[index].isDeleted else { continue }
            if records[index].item.id == itemID || records[index].item.seriesID == itemID {
                records[index].isDeleted = true
                changed = true
            }
        }
        if changed {
            try persist(records, for: sourceID)
        }
        return changed
    }

    private func persist(_ records: [AppPlaybackRecord], for sourceID: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(records).write(to: url(sourceID), options: .atomic)
    }
}

@MainActor
final class AppPlaybackRecorder {
    private let store: AppPlaybackHistoryStore
    private let calendar: Calendar
    private var clock = PlaybackWatchClock()
    private var sourceID = ""
    private var item: MediaItem?
    private var sessionID = UUID()
    private var records: [Date: AppPlaybackRecord] = [:]
    private var lastSaveTime = 0.0
    private var savedSeconds: [Date: Double] = [:]
    private(set) var pendingWrite: Task<Void, Never>?

    init(store: AppPlaybackHistoryStore = .shared, calendar: Calendar = .current) {
        self.store = store
        self.calendar = calendar
    }

    func start(sourceID: String, item: MediaItem) {
        finish()
        self.sourceID = sourceID
        self.item = item
        sessionID = UUID()
        records = [:]
        savedSeconds = [:]
        clock.reset()
        lastSaveTime = ProcessInfo.processInfo.systemUptime
    }

    func sample(position: Double, playing: Bool, buffering: Bool, rate: Double,
                time: Double = ProcessInfo.processInfo.systemUptime, date: Date = Date()) {
        guard let item else { return }
        let seconds = clock.sample(position: position, playing: playing, buffering: buffering, rate: rate, time: time)
        if seconds > 0 {
            // Split midnight at local calendar boundaries, including 23/25-hour DST days.
            var start = date.addingTimeInterval(-seconds)
            while start < date {
                let day = calendar.startOfDay(for: start)
                let end = min(date, calendar.date(byAdding: .day, value: 1, to: day) ?? date)
                guard end > start else { break }
                var record = records[day] ?? AppPlaybackRecord(
                    id: "\(sessionID.uuidString):\(day.timeIntervalSince1970)", sourceID: sourceID,
                    item: item, day: day, watchedAt: end, seconds: 0)
                record.seconds += end.timeIntervalSince(start)
                record.watchedAt = calendar.isDate(end, inSameDayAs: day) ? end : end.addingTimeInterval(-0.00001)
                records[day] = record
                start = end
            }
        }
        if !playing || buffering || time - lastSaveTime >= 15 {
            checkpoint()
            lastSaveTime = time
        }
    }

    func discontinuity() { clock.reset() }

    @discardableResult
    func checkpoint() -> Task<Void, Never>? {
        let snapshot = Array(records.values)
        guard !snapshot.isEmpty else { return pendingWrite }
        let totals = records.mapValues(\.seconds)
        guard totals != savedSeconds else { return pendingWrite }
        savedSeconds = totals
        let previous = pendingWrite
        let store = store
        let session = sessionID
        pendingWrite = Task {
            await previous?.value
            do {
                for record in snapshot { try await store.save(record) }
                NotificationCenter.default.post(name: AppPlaybackHistoryStore.changed, object: nil)
            } catch {
                if self.sessionID == session { self.savedSeconds = [:] }
                PlaybackLog.error("App 播放时长保存失败: \(error)")
            }
        }
        return pendingWrite
    }

    @discardableResult
    func finish() -> Task<Void, Never>? {
        let task = checkpoint()
        item = nil
        records = [:]
        savedSeconds = [:]
        clock.reset()
        return task
    }

    static func localItem(for request: PlaybackRequest) -> MediaItem {
        if let identity = request.fileLibraryIdentity {
            return MediaItem(id: identity.itemID, name: request.title, kind: .other)
        }
        // Hash the URI so local filenames/URLs cannot collide, without persisting credentials.
        var components = URLComponents(string: request.uri)
        components?.user = nil
        components?.password = nil
        components?.query = nil
        components?.fragment = nil
        let identity = components?.string ?? request.uri
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        let title: String
        if let titleURL = URL(string: request.title), titleURL.scheme != nil {
            title = titleURL.lastPathComponent.isEmpty ? (titleURL.host ?? "直连播放") : titleURL.lastPathComponent
        } else { title = request.title }
        return MediaItem(id: "local:\(digest)", name: title, kind: .other)
    }
}
