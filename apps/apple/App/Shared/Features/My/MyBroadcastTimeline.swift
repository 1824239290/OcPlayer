import BangumiKit
import CoreModel
import CryptoKit
import DiagnosticsKit
import Foundation

/// Public schedule data; never receives media-server credentials.
struct MyBroadcastRecord: Codable, Equatable, Sendable {
    struct Site: Codable, Equatable, Sendable {
        var site: String
        var id: String?
    }
    var title: String
    var titleTranslate: [String: [String]]?
    var type: String
    var begin: String?
    var broadcast: String?
    var end: String?
    var sites: [Site]

    var subjectID: Int? { sites.first { $0.site == "bangumi" }?.id.flatMap(Int.init) }
    var titles: [String] { [title] + (titleTranslate?.values.flatMap { $0 } ?? []) }
    var tmdbSeason: Int? {
        for site in sites where site.site == "tmdb" {
            let parts = (site.id ?? "").split(separator: "/")
            if parts.count == 4, parts[0] == "tv", parts[2] == "season" { return Int(parts[3]) }
        }
        return nil
    }
    var schedule: MyBroadcastSchedule? {
        if let broadcast, !broadcast.isEmpty { return MyBroadcastSchedule(broadcast, end: end) }
        // bangumi-data documents begin as the compatibility fallback for missing broadcast.
        guard let begin, !begin.isEmpty else { return nil }
        return MyBroadcastSchedule("R/\(begin)/P7D", end: end)
    }
    func isUpdating(at now: Date) -> Bool {
        guard type == "tv" || type == "web" else { return false }
        if let begin = MyBroadcastSchedule.date(begin), begin > now { return false }
        if let end = MyBroadcastSchedule.date(end), end < now { return false }
        if let broadcast, broadcast.hasSuffix("/P0D") { return false }
        return true
    }

    /// 丢弃播放页链接等无关站点，仅保留匹配和外部编号识别所需字段。
    func compacted() -> MyBroadcastRecord {
        let keptSites = sites.filter { $0.site == "bangumi" || $0.site == "tmdb" || $0.site == "mal" || $0.site == "aniList" }
        return MyBroadcastRecord(
            title: title,
            titleTranslate: titleTranslate,
            type: type,
            begin: begin,
            broadcast: broadcast,
            end: end,
            sites: keptSites
        )
    }
}

struct MyBroadcastDataset: Equatable, Sendable {
    var items: [MyBroadcastRecord]
    var inactiveSubjectIDs: Set<Int>

    static let empty = MyBroadcastDataset(items: [], inactiveSubjectIDs: [])
    var isEmpty: Bool { items.isEmpty && inactiveSubjectIDs.isEmpty }

    /// 精简 9,000+ 条历史记录：活跃/未开播保留精简字段，已完结或非更新条目仅保留 Bangumi ID 集合用于排除。
    static func compact(records: [MyBroadcastRecord], now: Date) -> MyBroadcastDataset {
        enum Entry {
            case active(MyBroadcastRecord)
            case inactive
        }
        let inactiveCutoff = now.addingTimeInterval(-86_400)
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plainFormatter = ISO8601DateFormatter()
        plainFormatter.formatOptions = [.withInternetDateTime]
        var byID: [Int: Entry] = [:]
        byID.reserveCapacity(records.count)
        for record in records {
            guard let id = record.subjectID else { continue }
            let endDate = MyBroadcastSchedule.date(record.end, fractional: fractionalFormatter, plain: plainFormatter)
            let permanentlyInactive = (record.type != "tv" && record.type != "web")
                || (record.broadcast?.hasSuffix("/P0D") ?? false)
                || (endDate.map { $0 < inactiveCutoff } ?? false)
            if permanentlyInactive {
                byID[id] = .inactive
            } else {
                byID[id] = .active(record.compacted())
            }
        }
        var active: [MyBroadcastRecord] = []
        var inactive = Set<Int>()
        for (id, entry) in byID {
            switch entry {
            case let .active(record):
                active.append(record)
            case .inactive:
                inactive.insert(id)
            }
        }
        active.sort { ($0.subjectID ?? 0) < ($1.subjectID ?? 0) }
        return MyBroadcastDataset(items: active, inactiveSubjectIDs: inactive)
    }
}

struct MyBroadcastSchedule: Codable, Equatable, Sendable {
    var anchor: Date
    var days: Int?
    var months: Int?
    var end: Date?

    init?(_ value: String, end: String?) {
        let parts = value.split(separator: "/")
        guard parts.count == 3, parts[0] == "R", let date = Self.date(String(parts[1])) else { return nil }
        anchor = date
        self.end = Self.date(end)
        switch parts[2] {
        case "P1D": days = 1
        case "P7D": days = 7
        case "P1M": months = 1
        default: return nil
        }
    }

    static func date(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }

    static func date(_ raw: String?, fractional: ISO8601DateFormatter, plain: ISO8601DateFormatter) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return fractional.date(from: raw) ?? plain.date(from: raw)
    }

    /// Source recurrence is in UTC; render occurrences in the user's calendar/time zone.
    func occurrence(on day: Date, calendar: Calendar) -> Date? {
        let start = calendar.startOfDay(for: day)
        guard let finish = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
        var candidate: Date
        if let days {
            let interval = Double(days) * 86_400
            let steps = max(0, ceil(start.timeIntervalSince(anchor) / interval))
            candidate = anchor.addingTimeInterval(steps * interval)
        } else {
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            let steps = max(0, utc.dateComponents([.month], from: anchor, to: start).month ?? 0)
            guard let date = utc.date(byAdding: .month, value: steps, to: anchor) else { return nil }
            candidate = date
            if candidate < start {
                guard let next = utc.date(byAdding: .month, value: steps + 1, to: anchor) else { return nil }
                candidate = next
            }
        }
        guard candidate >= start, candidate < finish, end.map({ candidate <= $0 }) ?? true else { return nil }
        return candidate
    }
}

struct MyBroadcastEntry: Codable, Equatable, Identifiable, Sendable {
    var subject: BangumiSubjectDTO
    var mediaID: String
    var weekday: Int
    var schedule: MyBroadcastSchedule?
    var id: Int { subject.id }
}

struct MyBroadcastOccurrence: Identifiable {
    var entry: MyBroadcastEntry
    var date: Date?
    var id: Int { entry.id }
    func subtitle(calendar: Calendar) -> String {
        guard let date else { return "更新时间待定" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "HH:mm"
        return "\(formatter.string(from: date)) 更新"
    }
}

enum MyBroadcastTimeline {
    static func build(watching: [BangumiSubjectDTO], calendar: [BangumiCalendarDayDTO],
                      records: [MyBroadcastRecord], inactiveSubjectIDs: Set<Int> = [],
                      library: [MediaItem], links: [String: Int], now: Date) -> [MyBroadcastEntry] {
        let onAir = Dictionary(calendar.flatMap { day in day.items.map { ($0.id, day.id) } },
                               uniquingKeysWith: { first, _ in first })
        let data = Dictionary(records.compactMap { record in record.subjectID.map { ($0, record) } },
                              uniquingKeysWith: { _, last in last })
        let libraryByID = Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<Int>()
        return watching.compactMap { subject in
            guard seen.insert(subject.id).inserted, let weekday = onAir[subject.id] else { return nil }
            let record = data[subject.id]
            if record == nil, inactiveSubjectIDs.contains(subject.id) { return nil }
            if let record, !record.isUpdating(at: now) { return nil }
            guard let media = match(subject: subject, record: record, library: library,
                                    libraryByID: libraryByID, links: links) else { return nil }
            return MyBroadcastEntry(subject: subject, mediaID: media.id, weekday: weekday,
                                    schedule: record?.schedule)
        }
    }

    static func occurrences(_ entries: [MyBroadcastEntry], weekday: Int, now: Date,
                            calendar: Calendar = .current) -> [MyBroadcastOccurrence] {
        let today = calendar.startOfDay(for: now)
        let currentWeekday = (calendar.component(.weekday, from: today) + 5) % 7 + 1
        guard let day = calendar.date(byAdding: .day, value: weekday - currentWeekday, to: today) else { return [] }
        return entries.compactMap { entry in
            if let schedule = entry.schedule {
                guard schedule.end.map({ $0 >= now }) ?? true,
                      let date = schedule.occurrence(on: day, calendar: calendar) else { return nil }
                return MyBroadcastOccurrence(entry: entry, date: date)
            }
            return entry.weekday == weekday ? MyBroadcastOccurrence(entry: entry, date: nil) : nil
        }.sorted {
            if $0.date != $1.date { return ($0.date ?? .distantFuture) < ($1.date ?? .distantFuture) }
            return $0.id < $1.id
        }
    }

    /// Existing explicit links and external IDs take priority; title fallback is exact,
    /// preserving season/part words so that another season cannot establish availability.
    static func match(subject: BangumiSubjectDTO, record: MyBroadcastRecord?,
                      library: [MediaItem], libraryByID: [String: MediaItem]? = nil,
                      links: [String: Int]) -> MediaItem? {
        let byID = libraryByID ?? Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let available = library.filter {
            guard ($0.kind == .series || $0.kind == .season), ($0.childCount.map { $0 > 0 } ?? true) else { return false }
            // A series container alone cannot prove a later season is in the library.
            if let season = record?.tmdbSeason, season > 1 {
                return $0.kind == .season && $0.seasonNumber == season
            }
            return true
        }
        if let linked = available.first(where: { links[$0.id] == subject.id }) { return linked }
        let titles = Set(([subject.name, subject.nameCN] + (record?.titles ?? [])).map(normalize).filter { !$0.isEmpty })
        for item in available where links[item.id] == nil {
            if let record {
                if let mal = item.malID, record.sites.contains(where: { $0.site == "mal" && $0.id == mal }) { return item }
                if let anilist = item.anilistID, record.sites.contains(where: { $0.site == "aniList" && $0.id == anilist }) { return item }
                for site in record.sites where site.site == "tmdb" {
                    let parts = (site.id ?? "").split(separator: "/")
                    guard parts.count >= 2, parts[0] == "tv" else { continue }
                    let parent = item.seriesID.flatMap { byID[$0] }
                    // TMDB assigns seasons their own numeric IDs. A tv/.../season/... URL
                    // contains the parent show's ID, not that season's ProviderIds.Tmdb.
                    let showID = item.kind == .season ? parent?.tmdbID : item.tmdbID
                    guard showID == String(parts[1]) else { continue }
                    if parts.count == 2, item.kind == .series { return item }
                    if parts.count == 4, parts[2] == "season", item.kind == .season,
                       item.seasonNumber == Int(parts[3]) { return item }
                }
            }
            if [item.name, item.originalTitle ?? ""].contains(where: { titles.contains(normalize($0)) }) { return item }
        }
        return nil
    }

    private static func normalize(_ raw: String) -> String {
        let simplified = raw.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? raw
        let folded = simplified.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                                        locale: Locale(identifier: "en_US_POSIX"))
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }
}

/// 精简持久化 + SWR 后台静默更新 + ETag 304 协商 + 多 CDN 回退 + 失败冷却。
actor MyBroadcastDataStore {
    static let shared = MyBroadcastDataStore()
    static let didUpdateNotification = Notification.Name("OcPlayer.MyBroadcastDataStore.didUpdate")
    static let sourceURL = URL(string: "https://unpkg.com/bangumi-data@0.3/dist/data.json")!
    static let defaultSourceURLs: [URL] = [
        URL(string: "https://cdn.jsdelivr.net/npm/bangumi-data@0.3/dist/data.json")!,
        sourceURL
    ]

    private struct RawDataset: Codable { var items: [MyBroadcastRecord] }
    private struct LegacySnapshot: Codable { var fetchedAt: Date; var items: [MyBroadcastRecord] }
    private struct CompactSnapshot: Codable, Equatable, Sendable {
        static let currentVersion = 2
        var version: Int
        var fetchedAt: Date
        var checkedAt: Date
        var sourceURL: String?
        var etag: String?
        var lastModified: String?
        var items: [MyBroadcastRecord]
        var inactiveSubjectIDs: [Int]

        var dataset: MyBroadcastDataset {
            MyBroadcastDataset(items: items, inactiveSubjectIDs: Set(inactiveSubjectIDs))
        }
    }

    private enum RefreshOutcome: Sendable {
        case notModified(sourceURL: String, etag: String?, lastModified: String?)
        case updated(dataset: MyBroadcastDataset, sourceURL: String, etag: String?, lastModified: String?)
    }

    private var snapshot: CompactSnapshot?
    private var inFlight: Task<MyBroadcastDataset, Error>?
    private var lastFailureAt: Date?
    private let directory: URL
    private let session: URLSession
    private let sourceURLs: [URL]
    private let freshnessInterval: TimeInterval
    private let failureCooldown: TimeInterval
    private let attemptTimeout: TimeInterval

    init(
        directory: URL = OcPlayerStorage.defaultRoot.appending(path: "BroadcastSchedule"),
        session: URLSession = .shared,
        sourceURLs: [URL] = MyBroadcastDataStore.defaultSourceURLs,
        freshnessInterval: TimeInterval = 12 * 3_600,
        failureCooldown: TimeInterval = 15 * 60,
        attemptTimeout: TimeInterval = 10
    ) {
        self.directory = directory
        self.session = session
        self.sourceURLs = sourceURLs.isEmpty ? Self.defaultSourceURLs : sourceURLs
        self.freshnessInterval = freshnessInterval
        self.failureCooldown = failureCooldown
        self.attemptTimeout = attemptTimeout
    }

    func load(now: Date = Date()) async throws -> [MyBroadcastRecord] {
        try await loadDataset(now: now, forceRefresh: false).items
    }

    func loadDataset(now: Date = Date(), forceRefresh: Bool = false) async throws -> MyBroadcastDataset {
        loadFromDiskIfNeeded(now: now)
        if let snapshot, !snapshot.dataset.isEmpty {
            if !forceRefresh {
                if now.timeIntervalSince(snapshot.checkedAt) < freshnessInterval {
                    return snapshot.dataset
                }
                if !inFailureCooldown(at: now) {
                    _ = startRefresh(now: now, current: snapshot)
                }
                return snapshot.dataset
            }
            do {
                return try await startRefresh(now: now, current: snapshot).value
            } catch {
                return snapshot.dataset
            }
        }
        if !forceRefresh, inFailureCooldown(at: now) {
            throw URLError(.notConnectedToInternet)
        }
        return try await startRefresh(now: now, current: nil).value
    }

    /// 供测试等待后台 SWR 刷新完成。
    func waitForBackgroundRefresh() async {
        guard let inFlight else { return }
        _ = try? await inFlight.value
    }

    private func inFailureCooldown(at now: Date) -> Bool {
        guard let lastFailureAt else { return false }
        return now.timeIntervalSince(lastFailureAt) < failureCooldown
    }

    private func startRefresh(now: Date, current: CompactSnapshot?) -> Task<MyBroadcastDataset, Error> {
        if let inFlight { return inFlight }
        let session = session
        let urls = sourceURLs
        let timeout = attemptTimeout
        // 脱离调用方任务取消，避免切换页面中断正在进行的公开数据集更新。
        let task = Task.detached(priority: .utility) { [weak self] () async throws -> MyBroadcastDataset in
            var lastError: Error = URLError(.badServerResponse)
            for url in urls {
                do {
                    var request = URLRequest(url: url)
                    request.cachePolicy = .reloadIgnoringLocalCacheData
                    request.timeoutInterval = timeout
                    request.setValue("OcPlayer/0.3.0 (broadcast schedule)", forHTTPHeaderField: "User-Agent")
                    if let current, current.sourceURL == url.absoluteString {
                        if let etag = current.etag, !etag.isEmpty {
                            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
                        } else if let lastModified = current.lastModified, !lastModified.isEmpty {
                            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
                        }
                    }
                    let (data, response) = try await session.data(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw URLError(.badServerResponse)
                    }
                    let responseETag = http.value(forHTTPHeaderField: "ETag")
                    let responseLastModified = http.value(forHTTPHeaderField: "Last-Modified")
                    if http.statusCode == 304, current != nil {
                        let outcome = RefreshOutcome.notModified(
                            sourceURL: url.absoluteString,
                            etag: responseETag,
                            lastModified: responseLastModified
                        )
                        if let self {
                            return await self.commitRefresh(outcome, now: now, previous: current)
                        }
                        return current?.dataset ?? .empty
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        throw URLError(.badServerResponse)
                    }
                    let decoded = try JSONDecoder().decode(RawDataset.self, from: data).items
                    let compacted = MyBroadcastDataset.compact(records: decoded, now: now)
                    guard !compacted.isEmpty else { throw URLError(.cannotParseResponse) }
                    let outcome = RefreshOutcome.updated(
                        dataset: compacted,
                        sourceURL: url.absoluteString,
                        etag: responseETag,
                        lastModified: responseLastModified
                    )
                    if let self {
                        return await self.commitRefresh(outcome, now: now, previous: current)
                    }
                    return compacted
                } catch {
                    lastError = error
                }
            }
            if let self {
                await self.recordFailure(at: now)
            }
            throw lastError
        }
        inFlight = task
        return task
    }

    private func commitRefresh(_ outcome: RefreshOutcome, now: Date, previous: CompactSnapshot?) -> MyBroadcastDataset {
        inFlight = nil
        lastFailureAt = nil
        let next: CompactSnapshot
        let didContentChange: Bool
        switch outcome {
        case let .notModified(sourceURL, etag, lastModified):
            guard let previous else { return .empty }
            next = CompactSnapshot(
                version: CompactSnapshot.currentVersion,
                fetchedAt: previous.fetchedAt,
                checkedAt: now,
                sourceURL: sourceURL,
                etag: etag ?? previous.etag,
                lastModified: lastModified ?? previous.lastModified,
                items: previous.items,
                inactiveSubjectIDs: previous.inactiveSubjectIDs
            )
            didContentChange = false
        case let .updated(dataset, sourceURL, etag, lastModified):
            let sortedInactive = dataset.inactiveSubjectIDs.sorted()
            next = CompactSnapshot(
                version: CompactSnapshot.currentVersion,
                fetchedAt: now,
                checkedAt: now,
                sourceURL: sourceURL,
                etag: etag,
                lastModified: lastModified,
                items: dataset.items,
                inactiveSubjectIDs: sortedInactive
            )
            didContentChange = previous.map { $0.dataset != dataset } ?? true
        }
        snapshot = next
        persist(next)
        if didContentChange, previous != nil {
            Task { @MainActor in
                NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)
            }
        }
        return next.dataset
    }

    private func recordFailure(at now: Date) {
        inFlight = nil
        lastFailureAt = now
    }

    private var fileURL: URL { directory.appending(path: "bangumi-data.json") }

    private func loadFromDiskIfNeeded(now: Date) {
        guard snapshot == nil, let data = try? Data(contentsOf: fileURL) else { return }
        if let compact = try? JSONDecoder().decode(CompactSnapshot.self, from: data),
           compact.version == CompactSnapshot.currentVersion,
           !compact.dataset.isEmpty {
            snapshot = compact
            return
        }
        if let legacy = try? JSONDecoder().decode(LegacySnapshot.self, from: data), !legacy.items.isEmpty {
            let compacted = MyBroadcastDataset.compact(records: legacy.items, now: now)
            guard !compacted.isEmpty else { return }
            let migrated = CompactSnapshot(
                version: CompactSnapshot.currentVersion,
                fetchedAt: legacy.fetchedAt,
                checkedAt: legacy.fetchedAt,
                sourceURL: nil,
                etag: nil,
                lastModified: nil,
                items: compacted.items,
                inactiveSubjectIDs: compacted.inactiveSubjectIDs.sorted()
            )
            snapshot = migrated
            persist(migrated)
        }
    }

    private func persist(_ value: CompactSnapshot) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(value) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// 轻量持久化最近一次匹配的放送列表，冷启动时立即展示上次结果再后台静默刷新。
actor MyBroadcastEntryCache {
    static let shared = MyBroadcastEntryCache()
    private let directory: URL
    private var memory: [String: [MyBroadcastEntry]] = [:]

    init(directory: URL = OcPlayerStorage.defaultRoot.appending(path: "BroadcastSchedule")) {
        self.directory = directory
    }

    func read(key: String, allowedSubjectIDs: Set<Int>) -> [MyBroadcastEntry]? {
        if let cached = memory[key] {
            return cached.filter { allowedSubjectIDs.contains($0.subject.id) }
        }
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([MyBroadcastEntry].self, from: data) else {
            return nil
        }
        memory[key] = decoded
        return decoded.filter { allowedSubjectIDs.contains($0.subject.id) }
    }

    func save(_ entries: [MyBroadcastEntry], key: String) {
        if memory[key] == entries { return }
        memory[key] = entries
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: fileURL(for: key), options: .atomic)
        }
    }

    private func fileURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "entries-\(hex).json")
    }
}
