using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace OcPlayer.Windows.Services;

internal sealed record BroadcastEntry(JsonElement Subject, int Weekday, DateTimeOffset? Anchor, string Period, DateTimeOffset? End);
internal sealed record LibraryCandidate(JsonElement Item, string Id, string ParentId, string Kind, int? SeasonNumber, string TmdbId, string MalId, string AniListId, string[] Titles);
internal sealed record BroadcastSiteRef(string Site, string Id);
internal sealed record BroadcastScheduleItem(long BangumiId, string Type, string Title, string[] TranslatedTitles, string Begin, string End, string Broadcast, BroadcastSiteRef[] Sites);

/// 精简后的 bangumi-data 索引：活跃/未开播条目仅保留匹配所需字段，已完结或非更新条目仅保留 Bangumi ID 用于排除。
internal sealed class BroadcastScheduleIndex
{
    public const int CurrentVersion = 2;
    public static BroadcastScheduleIndex Empty { get; } = new();

    public int Version { get; init; } = CurrentVersion;
    public DateTimeOffset FetchedAt { get; init; }
    public DateTimeOffset CheckedAt { get; init; }
    public string? SourceUrl { get; init; }
    public string? ETag { get; init; }
    public string? LastModified { get; init; }
    public BroadcastScheduleItem[] Active { get; init; } = [];
    public long[] InactiveBangumiIds { get; init; } = [];

    private Dictionary<long, BroadcastScheduleItem>? _activeById;
    private HashSet<long>? _inactiveIds;

    [JsonIgnore]
    public bool IsEmpty => Active.Length == 0 && InactiveBangumiIds.Length == 0;

    [JsonIgnore]
    public IReadOnlyDictionary<long, BroadcastScheduleItem> ActiveById => _activeById ??= BuildActiveMap();

    [JsonIgnore]
    public IReadOnlySet<long> InactiveIds => _inactiveIds ??= new HashSet<long>(InactiveBangumiIds);

    private Dictionary<long, BroadcastScheduleItem> BuildActiveMap()
    {
        var map = new Dictionary<long, BroadcastScheduleItem>(Active.Length);
        foreach (var item in Active) map[item.BangumiId] = item;
        return map;
    }

    internal BroadcastScheduleIndex WithChecked(DateTimeOffset checkedAt, string? sourceUrl, string? etag, string? lastModified) => new()
    {
        Version = CurrentVersion,
        FetchedAt = FetchedAt,
        CheckedAt = checkedAt,
        SourceUrl = sourceUrl ?? SourceUrl,
        ETag = etag ?? ETag,
        LastModified = lastModified ?? LastModified,
        Active = Active,
        InactiveBangumiIds = InactiveBangumiIds,
        _activeById = _activeById,
        _inactiveIds = _inactiveIds
    };

    internal bool ContentEquals(BroadcastScheduleIndex? other)
    {
        if (other is null) return false;
        if (Active.Length != other.Active.Length || InactiveBangumiIds.Length != other.InactiveBangumiIds.Length) return false;
        if (!InactiveBangumiIds.AsSpan().SequenceEqual(other.InactiveBangumiIds)) return false;
        for (var i = 0; i < Active.Length; i++)
        {
            var left = Active[i]; var right = other.Active[i];
            if (left.BangumiId != right.BangumiId || left.Type != right.Type || left.Title != right.Title
                || left.Begin != right.Begin || left.End != right.End || left.Broadcast != right.Broadcast) return false;
            if (!left.TranslatedTitles.SequenceEqual(right.TranslatedTitles)) return false;
            if (!left.Sites.SequenceEqual(right.Sites)) return false;
        }
        return true;
    }

    internal static BroadcastScheduleIndex Compact(JsonElement root, DateTimeOffset referenceNow, DateTimeOffset fetchedAt, DateTimeOffset checkedAt,
        string? sourceUrl = null, string? etag = null, string? lastModified = null)
    {
        if (root.ValueKind == JsonValueKind.Object && root.TryGetProperty("items", out var itemsElement)) root = itemsElement;
        if (root.ValueKind != JsonValueKind.Array) throw new JsonException("bangumi-data 缺少 items 数组。");
        return CompactElements(root.EnumerateArray(), referenceNow, fetchedAt, checkedAt, sourceUrl, etag, lastModified);
    }

    internal static BroadcastScheduleIndex FromJsonElements(IEnumerable<JsonElement> records, DateTimeOffset referenceNow) =>
        CompactElements(records, referenceNow, referenceNow, referenceNow);

    private static BroadcastScheduleIndex CompactElements(IEnumerable<JsonElement> records, DateTimeOffset referenceNow,
        DateTimeOffset fetchedAt, DateTimeOffset checkedAt, string? sourceUrl = null, string? etag = null, string? lastModified = null)
    {
        // 留出 24 小时余量避免时区边界导致刚完结条目提前折叠。
        var inactiveCutoff = referenceNow - TimeSpan.FromDays(1);
        var byId = new Dictionary<long, BroadcastScheduleItem?>();
        foreach (var record in records)
        {
            if (record.ValueKind != JsonValueKind.Object) continue;
            var sites = Json.Get(record, "sites");
            if (sites.ValueKind != JsonValueKind.Array) continue;
            long bangumiId = 0;
            var hasBangumiId = false;
            foreach (var site in sites.EnumerateArray())
                if (Json.Text(site, "site") == "bangumi" && long.TryParse(Json.Text(site, "id"), out var parsed)) { bangumiId = parsed; hasBangumiId = true; }
            if (!hasBangumiId) continue;

            var type = Json.Text(record, "type");
            var begin = Json.Text(record, "begin");
            var end = Json.Text(record, "end");
            var broadcast = Json.Text(record, "broadcast");
            var endDate = DateTimeOffset.TryParse(end, out var parsedEnd) ? parsedEnd : (DateTimeOffset?)null;
            var permanentlyInactive = type is not ("tv" or "web")
                || broadcast.EndsWith("/P0D", StringComparison.Ordinal)
                || (endDate is { } finished && finished < inactiveCutoff);
            if (permanentlyInactive) { byId[bangumiId] = null; continue; }

            var translated = new List<string>();
            var translatedNode = Json.Get(record, "titleTranslate");
            if (translatedNode.ValueKind == JsonValueKind.Object)
            {
                var seenTitles = new HashSet<string>(StringComparer.Ordinal);
                foreach (var language in translatedNode.EnumerateObject())
                {
                    if (language.Value.ValueKind != JsonValueKind.Array) continue;
                    foreach (var title in language.Value.EnumerateArray())
                    {
                        var text = title.ValueKind == JsonValueKind.String ? title.GetString() : null;
                        if (!string.IsNullOrWhiteSpace(text) && seenTitles.Add(text)) translated.Add(text);
                    }
                }
            }

            var filteredSites = new List<BroadcastSiteRef>();
            foreach (var site in sites.EnumerateArray())
            {
                var provider = Json.Text(site, "site");
                if (provider is not ("tmdb" or "mal" or "aniList")) continue;
                var externalId = Json.Text(site, "id");
                if (externalId.Length > 0) filteredSites.Add(new(provider, externalId));
            }

            byId[bangumiId] = new BroadcastScheduleItem(bangumiId, type, Json.Text(record, "title"),
                translated.ToArray(), begin, end, broadcast, filteredSites.ToArray());
        }

        var active = new List<BroadcastScheduleItem>();
        var inactive = new List<long>();
        foreach (var (id, item) in byId)
        {
            if (item is null) inactive.Add(id);
            else active.Add(item);
        }
        active.Sort((a, b) => a.BangumiId.CompareTo(b.BangumiId));
        inactive.Sort();
        return new BroadcastScheduleIndex
        {
            Version = CurrentVersion,
            FetchedAt = fetchedAt,
            CheckedAt = checkedAt,
            SourceUrl = sourceUrl,
            ETag = etag,
            LastModified = lastModified,
            Active = active.ToArray(),
            InactiveBangumiIds = inactive.ToArray()
        };
    }
}

/// 负责公开 bangumi-data 的精简落盘、SWR 后台静默更新、ETag 304 协商、多源回退与失败冷却。
internal sealed class BroadcastScheduleStore
{
    public const string IndexFileName = "bangumi-schedule-index.json";
    public const string LegacyFileName = "bangumi-data.json";
    private const string UserAgent = "OcPlayer/0.3.0 (broadcast schedule)";

    internal static readonly string[] DefaultSourceUrls =
    [
        "https://cdn.jsdelivr.net/npm/bangumi-data@0.3/dist/data.json",
        "https://unpkg.com/bangumi-data@0.3/dist/data.json"
    ];

    private static readonly JsonSerializerOptions SerializerOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    private static readonly HttpClient SharedPublicClient = CreateDefaultClient();

    private readonly HttpClient _client;
    private readonly string[] _sourceUrls;
    private readonly Func<DateTimeOffset> _clock;
    private readonly TimeSpan _freshness;
    private readonly TimeSpan _failureCooldown;
    private readonly TimeSpan _attemptTimeout;

    private readonly object _gate = new();
    private (string Path, DateTime Mtime, long Length, BroadcastScheduleIndex Index)? _memory;
    private readonly Dictionary<string, Task<(BroadcastScheduleIndex Index, bool Changed)>> _inFlight = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, DateTimeOffset> _lastFailure = new(StringComparer.OrdinalIgnoreCase);

    public event Action<string>? Updated;

    public static BroadcastScheduleStore Default { get; } = new();

    public BroadcastScheduleStore(HttpClient? client = null, string[]? sourceUrls = null, Func<DateTimeOffset>? clock = null,
        TimeSpan? freshness = null, TimeSpan? failureCooldown = null, TimeSpan? attemptTimeout = null)
    {
        _client = client ?? SharedPublicClient;
        _sourceUrls = sourceUrls is { Length: > 0 } ? sourceUrls : DefaultSourceUrls;
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
        _freshness = freshness ?? TimeSpan.FromHours(12);
        _failureCooldown = failureCooldown ?? TimeSpan.FromMinutes(15);
        _attemptTimeout = attemptTimeout ?? TimeSpan.FromSeconds(10);
    }

    private static HttpClient CreateDefaultClient()
    {
        var handler = new SocketsHttpHandler
        {
            AutomaticDecompression = DecompressionMethods.All,
            PooledConnectionLifetime = TimeSpan.FromMinutes(10)
        };
        var client = new HttpClient(handler) { Timeout = Timeout.InfiniteTimeSpan };
        client.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent", UserAgent);
        return client;
    }

    public async Task<BroadcastScheduleIndex> LoadAsync(string directory, CancellationToken token, bool forceRefresh = false)
    {
        var cached = await Task.Run(() => ReadOrMigrate(directory), token).ConfigureAwait(false);
        var now = _clock();
        if (cached is not null && !cached.IsEmpty)
        {
            if (!forceRefresh)
            {
                if (now - cached.CheckedAt < _freshness) return cached;
                if (!InFailureCooldown(directory, now)) _ = StartRefresh(directory, cached);
                return cached;
            }
            var (refreshed, _) = await StartRefresh(directory, cached).WaitAsync(token).ConfigureAwait(false);
            return refreshed.IsEmpty ? cached : refreshed;
        }
        if (!forceRefresh && InFailureCooldown(directory, now)) return BroadcastScheduleIndex.Empty;
        var (downloaded, _) = await StartRefresh(directory, null).WaitAsync(token).ConfigureAwait(false);
        return downloaded;
    }

    /// 等待当前目录正在进行的后台刷新（供测试断言后台 SWR 行为）。
    internal async Task WaitForInFlightAsync(string directory)
    {
        Task<(BroadcastScheduleIndex Index, bool Changed)>? pending;
        lock (_gate) _inFlight.TryGetValue(directory, out pending);
        if (pending is not null) await pending.ConfigureAwait(false);
    }

    private bool InFailureCooldown(string directory, DateTimeOffset now)
    {
        lock (_gate) return _lastFailure.TryGetValue(directory, out var failedAt) && now - failedAt < _failureCooldown;
    }

    private Task<(BroadcastScheduleIndex Index, bool Changed)> StartRefresh(string directory, BroadcastScheduleIndex? current)
    {
        lock (_gate)
        {
            if (_inFlight.TryGetValue(directory, out var existing)) return existing;
            var task = RefreshDetachedAsync(directory, current);
            _inFlight[directory] = task;
            return task;
        }
    }

    private async Task<(BroadcastScheduleIndex Index, bool Changed)> RefreshDetachedAsync(string directory, BroadcastScheduleIndex? current)
    {
        try
        {
            var result = await RefreshCoreAsync(directory, current).ConfigureAwait(false);
            if (result.Changed)
            {
                try { Updated?.Invoke(directory); }
                catch (Exception ex) { AppDiagnostics.Write("warn", "番剧放送刷新通知失败：" + ex.Message); }
            }
            return result;
        }
        catch (Exception ex)
        {
            AppDiagnostics.Write("warn", "番剧放送后台更新异常：" + ex.Message);
            lock (_gate) _lastFailure[directory] = _clock();
            return (current ?? BroadcastScheduleIndex.Empty, false);
        }
        finally
        {
            lock (_gate) _inFlight.Remove(directory);
        }
    }

    private async Task<(BroadcastScheduleIndex Index, bool Changed)> RefreshCoreAsync(string directory, BroadcastScheduleIndex? current)
    {
        var indexPath = Path.Combine(directory, IndexFileName);
        foreach (var url in _sourceUrls)
        {
            try
            {
                using var attempt = new CancellationTokenSource(_attemptTimeout);
                using var request = new HttpRequestMessage(HttpMethod.Get, url);
                request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
                if (current is not null && !current.IsEmpty && string.Equals(current.SourceUrl, url, StringComparison.OrdinalIgnoreCase))
                {
                    if (!string.IsNullOrEmpty(current.ETag)) request.Headers.TryAddWithoutValidation("If-None-Match", current.ETag);
                    else if (!string.IsNullOrEmpty(current.LastModified)) request.Headers.TryAddWithoutValidation("If-Modified-Since", current.LastModified);
                }

                // Public dataset only. No account token, media-server profile or authenticated client.
                using var response = await _client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, attempt.Token).ConfigureAwait(false);
                var now = _clock();
                if (response.StatusCode == HttpStatusCode.NotModified && current is not null && !current.IsEmpty)
                {
                    var refreshed = current.WithChecked(now, url, ReadETag(response), ReadLastModified(response));
                    await Task.Run(() => WriteIndex(indexPath, refreshed)).ConfigureAwait(false);
                    lock (_gate) _lastFailure.Remove(directory);
                    return (refreshed, false);
                }
                if (!response.IsSuccessStatusCode) continue;

                var etag = ReadETag(response);
                var lastModified = ReadLastModified(response);
                await using var stream = await response.Content.ReadAsStreamAsync(attempt.Token).ConfigureAwait(false);
                using var document = await JsonDocument.ParseAsync(stream, cancellationToken: attempt.Token).ConfigureAwait(false);
                var next = BroadcastScheduleIndex.Compact(document.RootElement, now, now, now, url, etag, lastModified);
                if (next.IsEmpty) continue;
                // 首次冷下载由调用方直接等待返回结果，仅在已有旧缓存且内容变化时广播后台更新事件。
                var changed = current is not null && !next.ContentEquals(current);
                await Task.Run(() => WriteIndex(indexPath, next)).ConfigureAwait(false);
                TryDeleteLegacy(Path.Combine(directory, LegacyFileName));
                lock (_gate) _lastFailure.Remove(directory);
                return (next, changed);
            }
            catch (Exception ex) when (ex is HttpRequestException or IOException or JsonException or OperationCanceledException or InvalidOperationException)
            {
                // 当前源失败则自动尝试下一个 CDN 备选源。
            }
        }
        lock (_gate) _lastFailure[directory] = _clock();
        return (current ?? BroadcastScheduleIndex.Empty, false);
    }

    private static string? ReadETag(HttpResponseMessage response) =>
        response.Headers.ETag?.ToString()
        ?? (response.Headers.TryGetValues("ETag", out var values) ? values.FirstOrDefault() : null);

    private static string? ReadLastModified(HttpResponseMessage response) =>
        response.Content.Headers.TryGetValues("Last-Modified", out var values) ? values.FirstOrDefault() : null;

    private BroadcastScheduleIndex? ReadOrMigrate(string directory)
    {
        var indexPath = Path.Combine(directory, IndexFileName);
        if (File.Exists(indexPath))
        {
            try
            {
                var info = new FileInfo(indexPath);
                var mtime = info.LastWriteTimeUtc; var length = info.Length;
                lock (_gate)
                    if (_memory is { } cached && string.Equals(cached.Path, indexPath, StringComparison.OrdinalIgnoreCase) && cached.Mtime == mtime && cached.Length == length)
                        return cached.Index;
                using var stream = File.OpenRead(indexPath);
                var index = JsonSerializer.Deserialize<BroadcastScheduleIndex>(stream, SerializerOptions);
                if (index is { Version: BroadcastScheduleIndex.CurrentVersion } && !index.IsEmpty)
                {
                    lock (_gate) _memory = (indexPath, mtime, length, index);
                    return index;
                }
            }
            catch (Exception ex) when (ex is IOException or JsonException or UnauthorizedAccessException) { }
        }

        var legacyPath = Path.Combine(directory, LegacyFileName);
        if (!File.Exists(legacyPath)) return null;
        try
        {
            var legacyTime = new DateTimeOffset(File.GetLastWriteTimeUtc(legacyPath), TimeSpan.Zero);
            BroadcastScheduleIndex migrated;
            using (var stream = File.OpenRead(legacyPath))
            using (var document = JsonDocument.Parse(stream))
                migrated = BroadcastScheduleIndex.Compact(document.RootElement, _clock(), legacyTime, legacyTime);
            if (migrated.IsEmpty) return null;
            WriteIndex(indexPath, migrated);
            TryDeleteLegacy(legacyPath);
            return migrated;
        }
        catch (Exception ex) when (ex is IOException or JsonException or UnauthorizedAccessException) { return null; }
    }

    private void WriteIndex(string indexPath, BroadcastScheduleIndex index)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(indexPath)!);
        var temporary = indexPath + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var stream = File.Create(temporary))
                JsonSerializer.Serialize(stream, index, SerializerOptions);
            File.Move(temporary, indexPath, true);
            var info = new FileInfo(indexPath);
            lock (_gate) _memory = (indexPath, info.LastWriteTimeUtc, info.Length, index);
        }
        finally
        {
            try { if (File.Exists(temporary)) File.Delete(temporary); }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
        }
    }

    private static void TryDeleteLegacy(string legacyPath)
    {
        try { if (File.Exists(legacyPath)) File.Delete(legacyPath); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
    }
}

internal static class BroadcastTimeline
{
    private static readonly object LibraryGate = new();
    private static (MediaServer Server, DateTimeOffset At, JsonElement[] Items, Dictionary<string, JsonElement> BySeries, LibraryCandidate[] Candidates)? _library;
    private static readonly object EntriesCacheGate = new();
    private static readonly Dictionary<string, BroadcastEntry[]> EntriesMemory = new(StringComparer.Ordinal);

    private sealed record CachedBroadcastEntry(JsonElement Subject, int Weekday, DateTimeOffset? Anchor, string Period, DateTimeOffset? End);

    public static event Action<string>? ScheduleUpdated
    {
        add => BroadcastScheduleStore.Default.Updated += value;
        remove => BroadcastScheduleStore.Default.Updated -= value;
    }

    public static Task<BroadcastScheduleIndex> ScheduleIndex(string directory, CancellationToken token, bool forceRefresh = false) =>
        BroadcastScheduleStore.Default.LoadAsync(directory, token, forceRefresh);

    private static string EntriesCachePath(string directory, string cacheKey)
    {
        var hash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(cacheKey)))[..16];
        return Path.Combine(directory, "BroadcastCache", $"entries-{hash}.json");
    }

    public static BroadcastEntry[]? TryGetCachedEntries(string directory, string cacheKey)
    {
        var fullKey = directory + "|" + cacheKey;
        lock (EntriesCacheGate)
            if (EntriesMemory.TryGetValue(fullKey, out var cached)) return cached;
        var path = EntriesCachePath(directory, cacheKey);
        if (!File.Exists(path)) return null;
        try
        {
            using var stream = File.OpenRead(path);
            var rows = JsonSerializer.Deserialize<CachedBroadcastEntry[]>(stream);
            if (rows is null) return null;
            var entries = rows.Select(x => new BroadcastEntry(x.Subject.Clone(), x.Weekday, x.Anchor, x.Period, x.End)).ToArray();
            lock (EntriesCacheGate) EntriesMemory[fullKey] = entries;
            return entries;
        }
        catch (Exception ex) when (ex is IOException or JsonException or UnauthorizedAccessException) { return null; }
    }

    public static void SaveCachedEntries(string directory, string cacheKey, BroadcastEntry[] entries)
    {
        var fullKey = directory + "|" + cacheKey;
        lock (EntriesCacheGate)
        {
            if (EntriesMemory.TryGetValue(fullKey, out var existing) && EntriesEqual(existing, entries)) return;
            EntriesMemory[fullKey] = entries;
        }
        var path = EntriesCachePath(directory, cacheKey);
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            var payload = entries.Select(x => new CachedBroadcastEntry(x.Subject, x.Weekday, x.Anchor, x.Period, x.End)).ToArray();
            using (var stream = File.Create(temporary)) JsonSerializer.Serialize(stream, payload);
            File.Move(temporary, path, true);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
        finally
        {
            try { if (File.Exists(temporary)) File.Delete(temporary); }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
        }
    }

    internal static bool EntriesEqual(BroadcastEntry[]? left, BroadcastEntry[]? right)
    {
        if (ReferenceEquals(left, right)) return true;
        if (left is null || right is null || left.Length != right.Length) return false;
        for (var i = 0; i < left.Length; i++)
        {
            if (left[i].Weekday != right[i].Weekday || left[i].Anchor != right[i].Anchor
                || left[i].Period != right[i].Period || left[i].End != right[i].End
                || left[i].Subject.GetRawText() != right[i].Subject.GetRawText())
                return false;
        }
        return true;
    }

    private static (Dictionary<string, JsonElement> BySeries, LibraryCandidate[] Candidates) BuildLibraryIndex(JsonElement[] library)
    {
        var bySeries = new Dictionary<string, JsonElement>(StringComparer.OrdinalIgnoreCase);
        foreach (var item in library)
        {
            var itemId = Json.Text(item, "id");
            if (itemId.Length > 0) bySeries.TryAdd(itemId, item);
        }
        var candidates = library.Where(item => Json.Number(item, "childCount", 1) > 0).Select(item =>
        {
            var kind = Json.Text(item, "kind");
            return new LibraryCandidate(item, Json.Text(item, "id"), Json.First(item, "seriesID", "seriesId"), kind,
                kind == "season" ? (int?)Json.Number(item, "seasonNumber") : null,
                Json.First(item, "tmdbID", "tmdbId"), Json.First(item, "malID", "malId"), Json.First(item, "anilistID", "anilistId", "aniListID"),
                new[] { Json.Text(item, "name"), Json.Text(item, "originalTitle") }.Select(Normalize).Where(x => x.Length > 0).ToArray());
        }).ToArray();
        return (bySeries, candidates);
    }

    public static async Task<JsonElement[]> Library(MediaServer server, CancellationToken token)
    {
        lock (LibraryGate)
            if (_library is { } cached && ReferenceEquals(cached.Server, server) && DateTimeOffset.UtcNow - cached.At < TimeSpan.FromMinutes(5)) return cached.Items;
        var result = new List<JsonElement>(); var complete = false;
        for (var offset = 0; offset < 50000;)
        {
            var page = await server.Request("browse.library", new { startIndex = offset, limit = 500, recursive = true, kinds = new[] { "series", "season" }, sort = new { field = "name", ascending = true } }, token);
            var items = Json.Items(page); result.AddRange(items); offset += items.Length;
            var total = Json.Number(page, "totalRecordCount", Json.Number(page, "total", -1));
            if (items.Length == 0 || total >= 0 && offset >= total || total < 0 && items.Length < 500) { complete = true; break; }
        }
        if (!complete) throw new InvalidOperationException("媒体库过大，放送匹配未完成，请重试。");
        var rows = result.ToArray();
        var (bySeries, candidates) = await Task.Run(() => BuildLibraryIndex(rows), token).ConfigureAwait(false);
        lock (LibraryGate) _library = (server, DateTimeOffset.UtcNow, rows, bySeries, candidates);
        return rows;
    }

    internal static BroadcastEntry[] Match(JsonElement[] watching, JsonElement[] calendar, JsonElement[] library, JsonElement[] schedule,
        IEnumerable<BangumiMediaLink>? links = null, string? source = null) =>
        Match(watching, calendar, library, BroadcastScheduleIndex.FromJsonElements(schedule, DateTimeOffset.Now), links, source);

    internal static BroadcastEntry[] Match(JsonElement[] watching, JsonElement[] calendar, JsonElement[] library, BroadcastScheduleIndex schedule,
        IEnumerable<BangumiMediaLink>? links = null, string? source = null, DateTimeOffset? now = null)
    {
        var current = now ?? DateTimeOffset.Now;
        var days = new Dictionary<long, int>();
        foreach (var day in calendar) foreach (var subject in Json.Items(Json.Get(day, "items"))) days[(long)Json.Number(subject, "id")] = (int)Json.Number(Json.Get(day, "weekday"), "id");
        var activeSchedules = schedule.ActiveById;
        var inactiveIds = schedule.InactiveIds;
        var linksFiltered = (links ?? []).Where(x => source is null || x.Source == source).ToArray();
        Dictionary<string, JsonElement>? bySeries = null;
        LibraryCandidate[]? candidates = null;
        lock (LibraryGate) if (_library is { } lib && ReferenceEquals(lib.Items, library)) { bySeries = lib.BySeries; candidates = lib.Candidates; }
        if (bySeries is null || candidates is null) (bySeries, candidates) = BuildLibraryIndex(library);
        var entries = new List<BroadcastEntry>(); var seen = new HashSet<long>();
        foreach (var row in watching)
        {
            var subject = Json.Subject(row); var id = (long)Json.Number(subject, "id");
            if (!seen.Add(id) || !days.TryGetValue(id, out var weekday)) continue;
            if (inactiveIds.Contains(id)) continue;
            activeSchedules.TryGetValue(id, out var record);
            var begin = record is not null ? Date(record.Begin) : null;
            var end = record is not null ? Date(record.End) : null;
            var broadcast = record?.Broadcast ?? "";
            if (record is not null && (record.Type is not ("tv" or "web") || begin > current || end < current || broadcast.EndsWith("/P0D", StringComparison.Ordinal))) continue;
            var titles = new HashSet<string>(new[] { Json.Text(subject, "name"), Json.First(subject, "name_cn", "nameCN"), record?.Title ?? "" }.Select(Normalize).Where(x => x.Length > 0));
            if (record is not null) foreach (var title in record.TranslatedTitles) { var normalized = Normalize(title); if (normalized.Length > 0) titles.Add(normalized); }
            var season = 0;
            var siteList = record?.Sites ?? [];
            foreach (var site in siteList)
            {
                var parts = site.Id.Split('/');
                if (site.Site == "tmdb" && parts.Length == 4 && parts[2] == "season") int.TryParse(parts[3], out season);
            }
            long? Explicit(LibraryCandidate item)
            {
                return linksFiltered.FirstOrDefault(x => (x.SeriesId == item.Id || x.SeriesId == item.ParentId) && x.Season == item.SeasonNumber)?.SubjectId ??
                    (item.SeasonNumber is null or 1 ? linksFiltered.FirstOrDefault(x => (x.SeriesId == item.Id || x.SeriesId == item.ParentId) && x.Season is null)?.SubjectId : null);
            }
            bool External(LibraryCandidate item)
            {
                foreach (var site in siteList)
                {
                    var provider = site.Site; var externalId = site.Id;
                    if (provider == "mal" && externalId == item.MalId) return true;
                    if (provider == "aniList" && externalId == item.AniListId) return true;
                    if (provider != "tmdb") continue; var parts = externalId.Split('/'); if (parts.Length < 2 || parts[0] != "tv") continue;
                    var showTmdb = item.Kind == "season" ? (bySeries.TryGetValue(item.ParentId, out var parent) ? Json.First(parent, "tmdbID", "tmdbId") : "") : item.TmdbId;
                    if (parts[1] != showTmdb) continue;
                    if (parts.Length == 2 && item.Kind == "series" || parts.Length == 4 && parts[2] == "season" && item.Kind == "season" && int.TryParse(parts[3], out var number) && item.SeasonNumber == number) return true;
                }
                return false;
            }
            var available = false;
            foreach (var item in candidates)
            {
                if (!(season <= 1 || item.Kind == "season" && item.SeasonNumber == season)) continue;
                if (Explicit(item) is { } linked) { if (linked == id) { available = true; break; } continue; }
                if (External(item) || item.Titles.Any(title => titles.Contains(title))) { available = true; break; }
            }
            if (!available) continue;
            var recurrence = broadcast.Split('/');
            var anchor = recurrence.Length == 3 ? Date(recurrence[1]) : begin;
            var period = recurrence.Length == 3 ? recurrence[2] : "P7D";
            if (period is not ("P1D" or "P7D" or "P1M")) anchor = null;
            entries.Add(new(subject, weekday, anchor, period, end));
        }
        return entries.ToArray();
    }

    internal static IEnumerable<(BroadcastEntry Entry, DateTimeOffset? Time)> OnDay(IEnumerable<BroadcastEntry> entries, DateTime day)
    {
        var start = new DateTimeOffset(day.Date); var finish = new DateTimeOffset(day.Date.AddDays(1));
        var result = new List<(BroadcastEntry, DateTimeOffset?)>();
        foreach (var entry in entries)
        {
            if (entry.Anchor is not { } anchor)
            {
                if (entry.Weekday == ((int)day.DayOfWeek + 6) % 7 + 1) result.Add((entry, null));
                continue;
            }
            DateTimeOffset candidate;
            if (entry.Period == "P1M")
            {
                anchor = anchor.ToUniversalTime();
                var months = Math.Max(0, (start.UtcDateTime.Year - anchor.Year) * 12 + start.UtcDateTime.Month - anchor.Month);
                candidate = anchor.AddMonths(months); if (candidate < start) candidate = anchor.AddMonths(months + 1);
            }
            else { var seconds = entry.Period == "P1D" ? 86400 : 604800; candidate = anchor.AddSeconds(Math.Max(0, Math.Ceiling((start - anchor).TotalSeconds / seconds)) * seconds); }
            if (candidate >= start && candidate < finish && (entry.End is null || candidate <= entry.End)) result.Add((entry, candidate));
        }
        return result.OrderBy(x => x.Item2 ?? DateTimeOffset.MaxValue);
    }

    private static DateTimeOffset? Date(string value) => DateTimeOffset.TryParse(value, out var date) ? date : null;
    [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    private static extern int LCMapStringEx(string localeName, uint flags, string source, int sourceLength, StringBuilder destination, int destinationLength, nint version, nint reserved, nint sortHandle);
    internal static string Normalize(string title)
    {
        var simplified = new StringBuilder(title.Length * 3 + 8);
        // Request a terminating NUL. With an explicit source length LCMapStringEx does not
        // terminate its destination; StringBuilder marshalling could otherwise read stale
        // native buffer characters after the mapped title.
        if (OperatingSystem.IsWindows() && LCMapStringEx("zh-CN", 0x02000000, title, -1, simplified, simplified.Capacity, 0, 0, 0) > 0) title = simplified.ToString();
        return string.Concat(title.Normalize(NormalizationForm.FormKD).Where(char.IsLetterOrDigit)).ToUpperInvariant();
    }
}
