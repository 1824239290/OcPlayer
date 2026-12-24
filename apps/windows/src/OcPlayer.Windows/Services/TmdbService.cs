using System.Text.Json;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Preview;

namespace OcPlayer.Windows.Services;

internal sealed record TmdbPreferences(string ApiKey = "", string Language = "zh-CN", bool PreferText = true,
    bool ReplaceImages = false, bool ShowMissingEpisodes = true, bool UseMirror = false, string ApiMirror = "", string ImageMirror = "")
{
    public const string OfficialApiBase = "https://api.tmdb.org/3";
    public const string LegacyOfficialApiBase = "https://api.themoviedb.org/3";
    public bool Configured => !string.IsNullOrWhiteSpace(ApiKey);
    public bool UsesOfficialApi => !(UseMirror && ApiMirror.Length > 0);
    // api.themoviedb.org is DNS-poisoned on some networks while the official
    // api.tmdb.org alias stays reachable. Call() keeps the old host as fallback.
    public string ApiBase => UsesOfficialApi ? OfficialApiBase : Normalize(ApiMirror, false);
    public string ImageBase => UseMirror && ImageMirror.Length > 0 ? Normalize(ImageMirror, true) : "https://image.tmdb.org/t/p";
    public TmdbPreferences Validated()
    {
        if (ApiKey is null || ApiMirror is null || ImageMirror is null) throw new ArgumentException("TMDB 配置字段无效。");
        if (!new[] { "zh-CN", "zh-TW", "en", "ja", "ko" }.Contains(Language)) throw new ArgumentException("请选择支持的元数据语言。");
        if (ApiKey.Any(char.IsControl)) throw new ArgumentException("TMDB 凭据不能包含控制字符。");
        return this with { ApiKey = ApiKey.Trim(), ApiMirror = ApiMirror.Trim().Length == 0 ? "" : Normalize(ApiMirror, false),
            ImageMirror = ImageMirror.Trim().Length == 0 ? "" : Normalize(ImageMirror, true) };
    }
    public static string Normalize(string input, bool image)
    {
        input = input.Trim(); if (!input.Contains("://", StringComparison.Ordinal)) input = "https://" + input;
        if (!Uri.TryCreate(input, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https")
            || uri.Host.Length == 0 || uri.UserInfo.Length > 0 || uri.Query.Length > 0 || uri.Fragment.Length > 0)
            throw new ArgumentException("请输入有效的 HTTP(S) 根地址，不含账号、查询参数或片段。");
        if (uri.Scheme == "http" && !IsLocalOrPrivateHost(uri.DnsSafeHost))
            throw new ArgumentException("公网 TMDB 镜像必须使用 HTTPS。");
        var path = uri.AbsolutePath.TrimEnd('/');
        if (image) path = System.Text.RegularExpressions.Regex.Replace(path, @"/(?:w\d+|h\d+|original)(?:/.*)?$", "");
        if (path.Length == 0) path = image ? "/t/p" : "/3";
        return uri.GetLeftPart(UriPartial.Authority) + path;
    }

    private static bool IsLocalOrPrivateHost(string host)
    {
        if (host.Equals("localhost", StringComparison.OrdinalIgnoreCase)
            || host.EndsWith(".local", StringComparison.OrdinalIgnoreCase))
            return true;
        if (!System.Net.IPAddress.TryParse(host, out var ip)) return false;
        if (ip.IsIPv4MappedToIPv6) ip = ip.MapToIPv4();
        if (System.Net.IPAddress.IsLoopback(ip)) return true;
        var bytes = ip.GetAddressBytes();
        if (bytes.Length == 4)
            return bytes[0] == 10
                || (bytes[0] == 172 && bytes[1] is >= 16 and <= 31)
                || (bytes[0] == 192 && bytes[1] == 168)
                || (bytes[0] == 169 && bytes[1] == 254)
                || (bytes[0] == 100 && bytes[1] is >= 64 and <= 127);
        return ip.IsIPv6LinkLocal || (bytes.Length == 16 && (bytes[0] & 0xfe) == 0xfc);
    }
}

internal sealed class TmdbSettings
{
    private readonly string _resource;
    public TmdbPreferences Current { get; private set; } = new();
    public string? LoadWarning { get; private set; }
    public event Action? Changed;
    public TmdbSettings(string resource)
    {
        _resource = resource;
        try { var item = new global::Windows.Security.Credentials.PasswordVault().Retrieve(resource, "tmdb-settings"); item.RetrievePassword();
            Current = (JsonSerializer.Deserialize<TmdbPreferences>(item.Password) ?? new()).Validated(); }
        catch (System.Runtime.InteropServices.COMException ex) when (ex.HResult == unchecked((int)0x80070490)) { }
        catch (Exception ex) when (ex is JsonException or ArgumentException or System.Runtime.InteropServices.COMException)
        { LoadWarning = "未能读取 TMDB 设置；请重新配置，原凭据保留。"; }
    }
    public void Save(TmdbPreferences value)
    {
        value = value.Validated();
        new global::Windows.Security.Credentials.PasswordVault().Add(new global::Windows.Security.Credentials.PasswordCredential(_resource, "tmdb-settings", JsonSerializer.Serialize(value)));
        Current = value; LoadWarning = null; Changed?.Invoke();
    }
}

internal sealed record TmdbBatchProgress(int Completed, int Total, string CurrentTitle, int Added, int Skipped, int Unmatched, int Failed, int Seasons, bool Cancelled = false, string? Error = null)
{
    public override string ToString() => $"{Completed}/{Total} · {CurrentTitle}\n新补 {Added} · 跳过 {Skipped} · 匹配不上 {Unmatched} · 失败 {Failed} · 季 {Seasons}"
        + (Cancelled ? "\n已取消，成功结果已保留，下次执行会继续补全。" : "") + (Error is null ? "" : "\n" + Error);
}

internal sealed class TmdbService
{
    public const long CapacityBytes = 64L * 1024 * 1024;
    public long UsedBytes => CacheFiles.UsedBytes(_directory, CacheFiles.HashedJson);
    // Bump when the cached entity shape starts carrying fields that old entries
    // cannot have (collection parts, stills). An old entry is re-fetched once
    // instead of being treated as complete just because its TTL has not expired.
    private const int CacheFormatVersion = 2;
    private sealed record Cached(string Key, DateTimeOffset FetchedAt, JsonElement Data, int Version = 0);
    private readonly OcpCoreClient _core;
    private readonly string _directory;
    private readonly Dictionary<string, Cached> _cache = [];
    private readonly Queue<string> _cacheOrder = [];
    private readonly Dictionary<string, (SemaphoreSlim Gate, int Refs)> _entityLocks = [];
    private readonly object _cacheGate = new();
    private readonly Dictionary<string, string> _links = [];
    private readonly object _linksGate = new();
    private readonly object _fileIoGate = new();
    private readonly SemaphoreSlim _gate = new(4, 4);
    private long _clearGeneration;
    private int _pruneQueued;
    public TmdbSettings Settings { get; }
    public int EnrichedCount { get { lock (_linksGate) return _links.Values.Count(x => x.Length > 0); } }
    public string? MatchKey(DemoMedia media, string tenant) { lock (_linksGate) return _links.GetValueOrDefault(tenant + ":" + media.Id) is { Length: > 0 } key ? key : null; }
    private bool HasLink(string key) { lock (_linksGate) return _links.ContainsKey(key); }
    public void Bind(DemoMedia media, string tenant, string? entityKey)
    {
        if (entityKey is not null && !System.Text.RegularExpressions.Regex.IsMatch(entityKey, @"^(movie|tv|collection)/[1-9]\d*$")) throw new ArgumentException("TMDB 关联无效。");
        lock (_linksGate)
        {
            _links[tenant + ":" + media.Id] = entityKey ?? "";
            Write("links.json", _links);
        }
    }
    public TmdbBatchProgress? LastBatch { get; private set; }
    private int _batchRunning;
    public bool BatchRunning => Volatile.Read(ref _batchRunning) != 0;
    public TmdbService(OcpCoreClient core, string directory, string credentialResource = "OcPlayer.Windows")
    {
        _core = core; _directory = Path.Combine(directory, "Tmdb"); Directory.CreateDirectory(_directory); Settings = new(credentialResource);
        LoadStateFile(Path.Combine(_directory, "links.json"), path =>
        {
            foreach (var pair in JsonSerializer.Deserialize<Dictionary<string, string>>(File.ReadAllText(path)) ?? []) _links[pair.Key] = pair.Value;
        });
        LoadStateFile(Path.Combine(_directory, "batch.json"), path => LastBatch = JsonSerializer.Deserialize<TmdbBatchProgress>(File.ReadAllText(path)));
    }
    public void Maintain() => CacheFiles.Prune(_directory, CapacityBytes, CacheFiles.HashedJson, TimeSpan.FromDays(30), force: true);
    private static void LoadStateFile(string path, Action<string> load)
    {
        if (!File.Exists(path)) return;
        try { load(path); }
        catch (Exception ex) when (ex is JsonException or IOException) { /* Leave invalid data untouched; re-fetch when requested. */ }
    }
    private void RememberCache(string cacheKey, Cached entry, long? expectedGeneration = null)
    {
        lock (_cacheGate)
        {
            if (expectedGeneration is { } expected && Volatile.Read(ref _clearGeneration) != expected) return;
            if (!_cache.ContainsKey(cacheKey))
            {
                if (_cache.Count >= 256 && _cacheOrder.TryDequeue(out var evicted))
                    _cache.Remove(evicted);
                _cacheOrder.Enqueue(cacheKey);
            }
            _cache[cacheKey] = entry;
        }
    }
    public string Image(string path, string size = "w780") => string.IsNullOrEmpty(path) ? "" : Settings.Current.ImageBase + "/" + size + "/" + path.TrimStart('/');
    private static string Hash(string text) => Convert.ToHexStringLower(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(text)));
    private void Write(string name, object value, long? expectedGeneration = null)
    {
        var path = Path.Combine(_directory, name);
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        var payload = JsonSerializer.Serialize(value);
        lock (_fileIoGate)
        {
            if (expectedGeneration is { } expected && Volatile.Read(ref _clearGeneration) != expected) return;
            try { File.WriteAllText(temporary, payload); File.Move(temporary, path, true); }
            finally { try { if (File.Exists(temporary)) File.Delete(temporary); } catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { } }
        }
    }
    private SemaphoreSlim AcquireEntityLock(string cacheKey)
    {
        lock (_cacheGate)
        {
            if (_entityLocks.TryGetValue(cacheKey, out var entry))
            {
                _entityLocks[cacheKey] = (entry.Gate, entry.Refs + 1);
                return entry.Gate;
            }
            var gate = new SemaphoreSlim(1, 1);
            _entityLocks[cacheKey] = (gate, 1);
            return gate;
        }
    }
    private void ReleaseEntityLock(string cacheKey, SemaphoreSlim gate)
    {
        var dispose = false;
        lock (_cacheGate)
        {
            if (_entityLocks.TryGetValue(cacheKey, out var entry) && ReferenceEquals(entry.Gate, gate))
            {
                if (entry.Refs <= 1) { _entityLocks.Remove(cacheKey); dispose = true; }
                else _entityLocks[cacheKey] = (entry.Gate, entry.Refs - 1);
            }
        }
        if (dispose) gate.Dispose();
    }
    private async Task<JsonElement> Call(string method, object args, CancellationToken token, string? languageOverride = null)
    {
        var p = Settings.Current;
        var node = System.Text.Json.Nodes.JsonNode.Parse(JsonSerializer.Serialize(args))!.AsObject();
        node["apiKey"] = p.ApiKey; node["apiBase"] = p.ApiBase; node["language"] = languageOverride ?? (p.Language == "en" ? "en-US" : p.Language);
        var response = await _core.CallJSONAsync(method, node.ToJsonString(), token).ConfigureAwait(false); token.ThrowIfCancellationRequested();
        if (!response.Ok && p.UsesOfficialApi)
        {
            node["apiBase"] = TmdbPreferences.LegacyOfficialApiBase;
            var fallback = await _core.CallJSONAsync(method, node.ToJsonString(), token).ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            if (fallback.Ok) return fallback.Data.Clone();
        }
        if (!response.Ok) throw new InvalidOperationException($"TMDB 请求失败（{response.Code}），请检查凭据、镜像与网络。");
        return response.Data.Clone();
    }
    public Task<JsonElement> Search(string query, string mediaType, int? year, CancellationToken token) => Call("tmdb.search", new { query, mediaType, year }, token);
    private static readonly TimeSpan LegacyCacheRefreshWait = TimeSpan.FromSeconds(2.5);
    private static void Observe(Task task)
    {
        _ = task.ContinueWith(static completed => _ = completed.Exception, CancellationToken.None,
            TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
    }

    private async Task<JsonElement> Entity(string key, CancellationToken token)
    {
        var cacheKey = Settings.Current.Language + ":" + key;
        var generation = Volatile.Read(ref _clearGeneration);
        // Airing series/seasons refresh daily; completed movie metadata may stay cached for a month.
        var age = key.StartsWith("tv/", StringComparison.Ordinal) ? 1 : 30;
        var ttl = TimeSpan.FromDays(age);
        var now = DateTimeOffset.UtcNow;
        Cached? cached;
        lock (_cacheGate) _cache.TryGetValue(cacheKey, out cached);
        if (cached is not null && cached.Version == CacheFormatVersion && now - cached.FetchedAt < ttl) return cached.Data;
        var name = Hash(cacheKey) + ".json";
        var filePath = Path.Combine(_directory, name);
        // An unexpired pre-upgrade entry still carries a collection id and a
        // fallback backdrop. Do not hide those rails behind a slow network
        // refresh: use the old payload while the refresh runs, then keep the
        // refreshed payload for the next visit.
        Cached? legacy = cached is { } && now - cached.FetchedAt < ttl ? cached : null;
        if (cached is null)
        {
            var diskCached = await Task.Run(() =>
            {
                lock (_fileIoGate)
                {
                    if (!File.Exists(filePath)) return null;
                    try
                    {
                        if (JsonSerializer.Deserialize<Cached>(File.ReadAllText(filePath)) is { } loaded
                            && loaded.Key == cacheKey && now - loaded.FetchedAt < ttl)
                            return loaded;
                    }
                    catch (Exception ex) when (ex is JsonException or IOException) { }
                    return null;
                }
            }, token).ConfigureAwait(false);
            if (diskCached is not null)
            {
                RememberCache(cacheKey, diskCached, generation);
                if (diskCached.Version == CacheFormatVersion) return diskCached.Data;
                legacy = diskCached;
            }
        }
        // A legacy refresh can outlive the caller's short detail-page budget.
        // It must not depend on a caller token that may already be disposed;
        // cache generation still prevents writing after Clear().
        var refresh = RefreshEntity(cacheKey, key, name, filePath, ttl, generation,
            legacy is null ? token : CancellationToken.None);
        if (legacy is null) return await refresh.ConfigureAwait(false);
        try
        {
            return await refresh.WaitAsync(LegacyCacheRefreshWait, token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
        catch (Exception ex)
        {
            AppDiagnostics.Write("debug", $"TMDB 缓存刷新暂未完成（{key}），先显示旧缓存：{ex.Message}");
            Observe(refresh);
            return legacy.Data;
        }
    }

    private async Task<JsonElement> RefreshEntity(string cacheKey, string key, string name, string filePath,
        TimeSpan ttl, long generation, CancellationToken token)
    {
        var keyLock = AcquireEntityLock(cacheKey);
        try
        {
            await keyLock.WaitAsync(token).ConfigureAwait(false);
            try
            {
                lock (_cacheGate)
                {
                    if (_cache.TryGetValue(cacheKey, out var cached)
                        && cached.Version == CacheFormatVersion && DateTimeOffset.UtcNow - cached.FetchedAt < ttl)
                        return cached.Data;
                }
                await _gate.WaitAsync(token).ConfigureAwait(false);
                JsonElement data;
                try
                {
                    var parts = key.Split('/'); var id = long.Parse(parts[1]);
                    data = parts.Length == 4 ? await Call("tmdb.season", new { id, seasonNumber = int.Parse(parts[3]) }, token).ConfigureAwait(false)
                        : await Call("tmdb.entity", new { id, mediaType = parts[0] }, token).ConfigureAwait(false);
                    if (parts.Length == 4 && Settings.Current.Language != "en")
                    {
                        var entries = Json.Get(data, "episodes");
                        if (Json.Text(data, "name").Length == 0 || Json.Text(data, "overview").Length == 0
                            || entries.ValueKind == JsonValueKind.Array && entries.EnumerateArray().Any(x => Json.Text(x, "name").Length == 0 || Json.Text(x, "overview").Length == 0))
                        {
                            try
                            {
                                var fallback = await Call("tmdb.season", new { id, seasonNumber = int.Parse(parts[3]) }, token, "en-US").ConfigureAwait(false);
                                var merged = System.Text.Json.Nodes.JsonNode.Parse(data.GetRawText())!.AsObject();
                                foreach (var field in new[] { "name", "overview", "poster_path" }) if (Json.Text(data, field).Length == 0) merged[field] = Json.Text(fallback, field);
                                var other = Json.Get(fallback, "episodes");
                                var byNumber = new Dictionary<int, JsonElement>();
                                if (other.ValueKind == JsonValueKind.Array)
                                {
                                    foreach (var item in other.EnumerateArray())
                                    {
                                        if (item.ValueKind == JsonValueKind.Object)
                                            byNumber.TryAdd((int)Json.Number(item, "episode_number"), item);
                                    }
                                }
                                if (merged["episodes"] is System.Text.Json.Nodes.JsonArray episodeArray) foreach (var episode in episodeArray.OfType<System.Text.Json.Nodes.JsonObject>())
                                {
                                    if (episode["episode_number"] is null || !episode["episode_number"]!.AsValue().TryGetValue<int>(out var episodeNumber)) continue;
                                    if (!byNumber.TryGetValue(episodeNumber, out var translated)) continue;
                                    foreach (var field in new[] { "name", "overview", "still_path" }) if (string.IsNullOrEmpty(episode[field]?.GetValue<string>())) episode[field] = Json.Text(translated, field);
                                }
                                data = JsonSerializer.SerializeToElement(merged);
                            }
                            catch (Exception ex) when (ex is InvalidOperationException or ArgumentException or NullReferenceException or JsonException or FormatException or OverflowException)
                            { /* Optional English fallback must not discard primary metadata. */ }
                        }
                    }
                }
                finally { _gate.Release(); }
                if (Volatile.Read(ref _clearGeneration) == generation)
                {
                    var fresh = new Cached(cacheKey, DateTimeOffset.UtcNow, data, CacheFormatVersion);
                    RememberCache(cacheKey, fresh, generation);
                    await Task.Run(() => Write(name, fresh, generation)).ConfigureAwait(false);
                    if (Interlocked.CompareExchange(ref _pruneQueued, 1, 0) == 0)
                    {
                        _ = Task.Run(() =>
                        {
                            try
                            {
                                CacheFiles.Prune(_directory, CapacityBytes, CacheFiles.HashedJson, TimeSpan.FromDays(30), filePath);
                            }
                            finally { Interlocked.Exchange(ref _pruneQueued, 0); }
                        });
                    }
                }
                return data;
            }
            finally { keyLock.Release(); }
        }
        finally { ReleaseEntityLock(cacheKey, keyLock); }
    }
    public async Task<JsonElement?> Season(long seriesId, int number, CancellationToken token)
    {
        if (!Settings.Current.Configured) return null;
        return await Entity($"tv/{seriesId}/season/{number}", token).ConfigureAwait(false);
    }

    /// <summary>TMDB 合集数据（名称与全部 parts），供电影详情的「同系列电影」轨道使用。</summary>
    public async Task<TmdbCollectionData?> Collection(long id, CancellationToken token)
    {
        if (!Settings.Current.Configured) return null;
        var entity = await Entity($"collection/{id}", token).ConfigureAwait(false);
        var parts = Json.Get(entity, "parts");
        if (parts.ValueKind != JsonValueKind.Array) return null;
        var parsed = new List<TmdbCollectionPart>();
        foreach (var part in parts.EnumerateArray())
        {
            var tmdbId = (long)Json.Number(part, "id");
            if (tmdbId <= 0) continue;
            parsed.Add(new(tmdbId, Json.Text(part, "title"), Json.Text(part, "original_title"),
                Json.Text(part, "overview"), Json.Text(part, "poster_path"),
                Json.Text(part, "backdrop_path"), Json.Text(part, "release_date"),
                Json.Number(part, "vote_average")));
        }
        return new(Json.First(entity, "name", "title"), parsed.ToArray());
    }

    /// <summary>反查当前账号下指向某个 TMDB 电影条目的本地条目 id，顺序稳定。</summary>
    public string[] LinkedItemIDs(string tenant, long tmdbId)
    {
        var entityKey = "movie/" + tmdbId;
        var prefix = tenant + ":";
        lock (_linksGate)
            return _links.Where(pair => pair.Value == entityKey && pair.Key.StartsWith(prefix, StringComparison.Ordinal))
                .Select(pair => pair.Key[prefix.Length..])
                .Where(id => id.Length > 0)
                .OrderBy(id => id, StringComparer.Ordinal)
                .ToArray();
    }
    private async Task<string?> Resolve(DemoMedia media, string tenant, CancellationToken token)
    {
        var itemKey = tenant + ":" + media.Id;
        lock (_linksGate)
        {
            if (_links.TryGetValue(itemKey, out var existing)) return existing;
        }
        var type = media.Kind == "movie" ? "movie" : media.Kind == "boxSet" ? "collection" : "tv";
        if (media.TmdbId is > 0) return type + "/" + media.TmdbId;
        var item = new { name = media.Title, kind = media.Kind, originalTitle = media.OriginalTitle, year = int.TryParse(media.Year, out var y) ? (int?)y : null };
        var results = new List<JsonElement>();
        await _gate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            foreach (var query in new[] { media.Title, media.OriginalTitle }.Where(x => !string.IsNullOrWhiteSpace(x)).Distinct(StringComparer.OrdinalIgnoreCase))
            {
                var response = await Search(query, type, item.year, token).ConfigureAwait(false); if (response.ValueKind == JsonValueKind.Array) results.AddRange(response.EnumerateArray());
            }
        }
        finally { _gate.Release(); }
        var candidates = results.DistinctBy(x => Json.Number(x, "id")).Select(x => new { id = (long)Json.Number(x, "id"), mediaType = type,
            title = Json.First(x, "title", "name"), originalTitle = Json.First(x, "original_title", "original_name"),
            year = int.TryParse(Json.First(x, "release_date", "first_air_date").Split('-')[0], out var yr) ? (int?)yr : null, popularity = Json.Number(x, "popularity") }).ToArray();
        var rank = PlaybackSession.Require(await _core.CallAsync("tmdb.matcher", new { operation = "rank", item, candidates }, token).ConfigureAwait(false));
        var match = Json.Get(rank, "match");
        return Json.Get(match, "shouldApplyAutomatically").ValueKind == JsonValueKind.True ? Json.Text(match, "entityKey") : null;
    }
    /// <summary>按 TMDB 电影 ID 补全未入库电影的完整详情（不写入本地片库 links 映射）。</summary>
    public async Task<DemoMedia> EnrichUncollectedMovie(DemoMedia media, CancellationToken token)
    {
        if (!Settings.Current.Configured || media.UncollectedTmdbMovieId is not long tmdbId) return media;
        var entity = await Entity("movie/" + tmdbId, token).ConfigureAwait(false);
        var title = Json.First(entity, "title", "name");
        var originalTitle = Json.First(entity, "original_title", "original_name");
        var overview = Json.Text(entity, "overview");
        var releaseDate = Json.Text(entity, "release_date");
        var year = releaseDate.Length >= 4 && int.TryParse(releaseDate[..4], out var parsedYear)
            ? parsedYear.ToString() : media.Year;
        var genres = Json.Get(entity, "genres");
        var category = genres.ValueKind == JsonValueKind.Array
            ? string.Join(" / ", genres.EnumerateArray().Select(x => x.GetString()).Where(x => !string.IsNullOrWhiteSpace(x)))
            : media.Category;
        var cast = Json.Get(entity, "cast");
        var collectionId = (long)Json.Number(entity, "collection_id");
        if (collectionId <= 0)
        {
            var belongs = Json.Get(entity, "belongs_to_collection");
            if (belongs.ValueKind == JsonValueKind.Object) collectionId = (long)Json.Number(belongs, "id");
        }
        var poster = Image(Json.Text(entity, "poster_path"));
        var backdrop = Image(Json.Text(entity, "backdrop_path"), "original");
        var logo = Image(Json.Text(entity, "logo_path"), "w500");
        var rating = Json.Number(entity, "vote_average");
        var contentRating = Json.Text(entity, "content_rating");
        return media with
        {
            TmdbId = tmdbId,
            Title = title.Length > 0 ? title : media.Title,
            OriginalTitle = originalTitle.Length > 0 ? originalTitle : media.OriginalTitle,
            Year = year,
            Description = overview.Length > 0 ? overview : media.Description,
            Category = category.Length > 0 ? category : media.Category,
            Artwork = poster.Length > 0 ? poster : media.Artwork,
            LogoArtwork = logo.Length > 0 ? logo : media.LogoArtwork,
            BackdropArtwork = backdrop.Length > 0 ? backdrop : media.BackdropArtwork,
            DetailArtwork = backdrop.Length > 0 ? backdrop : media.DetailArtwork,
            CommunityRating = rating > 0 ? rating : media.CommunityRating,
            OfficialRating = contentRating.Length > 0 ? contentRating : media.OfficialRating,
            Cast = cast.ValueKind == JsonValueKind.Array
                ? cast.EnumerateArray().Select(x => new DemoPerson(Json.Text(x, "name"), Json.Text(x, "character"), Image(Json.Text(x, "profile_path"), "w185"))).ToArray()
                : media.Cast,
            Stills = StillUrls(entity, Image),
            CollectionId = collectionId > 0 ? collectionId : media.CollectionId
        };
    }

    public async Task<DemoMedia> Enrich(DemoMedia media, string tenantId, CancellationToken token)
    {
        if (!Settings.Current.Configured || media.Kind is not ("movie" or "series" or "boxSet")) return media;
        var generation = Volatile.Read(ref _clearGeneration);
        var key = await Resolve(media, tenantId, token).ConfigureAwait(false); if (string.IsNullOrEmpty(key)) return media;
        var entity = await Entity(key, token).ConfigureAwait(false);
        var linkKey = tenantId + ":" + media.Id;
        var needLinkWrite = false;
        lock (_linksGate)
        {
            if (Volatile.Read(ref _clearGeneration) == generation
                && (!_links.TryGetValue(linkKey, out var existingLink) || existingLink != key))
            {
                _links[linkKey] = key;
                needLinkWrite = true;
            }
        }
        if (needLinkWrite)
        {
            await Task.Run(() =>
            {
                lock (_linksGate)
                {
                    if (Volatile.Read(ref _clearGeneration) == generation) Write("links.json", _links, generation);
                }
            }).ConfigureAwait(false);
        }
        var p = Settings.Current;
        string Text(string current, string replacement) => replacement.Length > 0 && (p.PreferText || string.IsNullOrWhiteSpace(current)) ? replacement : current;
        string Art(string current, string replacement, string size = "w780") => replacement.Length > 0 && (p.ReplaceImages || string.IsNullOrWhiteSpace(current)) ? Image(replacement, size) : current;
        var episodes = media.Episodes; var seasons = media.Seasons; var seasonOverview = media.SeasonOverview;
        if (media.Kind == "series")
        {
            var availableSeasons = Json.Get(entity, "seasons");
            if (availableSeasons.ValueKind == JsonValueKind.Array)
            {
                var all = (seasons ?? []).ToList();
                foreach (var s in availableSeasons.EnumerateArray())
                {
                    var n = (int)Json.Number(s, "season_number");
                    var index = all.FindIndex(x => x.Number == n);
                    if (index >= 0) all[index] = all[index] with { Overview = Text(all[index].Overview, Json.Text(s, "overview")) };
                    else if (p.ShowMissingEpisodes) all.Add(new("tmdb:" + n, Json.Text(s, "name"), n, Overview: Json.Text(s, "overview")));
                }
                seasons = all.OrderBy(x => x.Number).ToArray();
            }
            var number = media.SelectedSeasonId?.StartsWith("tmdb:", StringComparison.Ordinal) == true && int.TryParse(media.SelectedSeasonId[5..], out var synthetic) ? synthetic : media.SeasonNumber ?? seasons?.FirstOrDefault(x => x.Id == media.SelectedSeasonId)?.Number
                ?? episodes?.FirstOrDefault()?.SeasonNumber ?? seasons?.FirstOrDefault(x => x.Number > 0)?.Number;
            if (number is not null)
            {
                var season = await Entity(key + "/season/" + number, token).ConfigureAwait(false);
                seasonOverview = Text(seasonOverview ?? "", Json.Text(season, "overview"));
                var merged = (episodes ?? []).Where(x => x.SeasonNumber == number && x.Available).ToList();
                var entries = Json.Get(season, "episodes");
                foreach (var ep in entries.ValueKind == JsonValueKind.Array ? entries.EnumerateArray().ToArray() : [])
                {
                    var n = (int)Json.Number(ep, "episode_number"); var index = merged.FindIndex(x => x.Number == n && x.SeasonNumber == number);
                    if (index >= 0) merged[index] = merged[index] with { Title = Text(merged[index].Title, Json.Text(ep, "name")), Artwork = Art(merged[index].Artwork, Json.Text(ep, "still_path")), Overview = Text(merged[index].Overview, Json.Text(ep, "overview")), AirDate = string.IsNullOrEmpty(merged[index].AirDate) ? Json.Text(ep, "air_date") : merged[index].AirDate };
                    else if (p.ShowMissingEpisodes) merged.Add(new(n, Json.Text(ep, "name"), Image(Json.Text(ep, "still_path")), false, SeasonNumber: number.Value, DurationSeconds: Json.Number(ep, "runtime") * 60, Overview: Json.Text(ep, "overview"), AirDate: Json.Text(ep, "air_date")));
                }
                episodes = merged.OrderBy(x => x.Number).ToArray();
            }
        }
        var genres = Json.Get(entity, "genres"); var cast = Json.Get(entity, "cast");
        var collectionId = (long)Json.Number(entity, "collection_id");
        if (collectionId <= 0)
        {
            var belongs = Json.Get(entity, "belongs_to_collection");
            if (belongs.ValueKind == JsonValueKind.Object) collectionId = (long)Json.Number(belongs, "id");
        }
        var stills = StillUrls(entity, Image);
        return media with { TmdbId = (long)Json.Number(entity, "id"), Title = Text(media.Title, Json.First(entity, "title", "name")),
            OriginalTitle = Text(media.OriginalTitle, Json.First(entity, "original_title", "original_name")), Description = Text(media.Description, Json.Text(entity, "overview")),
            Category = Text(media.Category, genres.ValueKind == JsonValueKind.Array ? string.Join(" / ", genres.EnumerateArray().Select(x => x.GetString())) : ""),
            Artwork = Art(media.Artwork, Json.Text(entity, "poster_path")), LogoArtwork = Art(media.LogoArtwork, Json.Text(entity, "logo_path"), "w500"), BackdropArtwork = Art(media.BackdropArtwork, Json.Text(entity, "backdrop_path"), "original"),
            DetailArtwork = Art(media.DetailArtwork, Json.Text(entity, "backdrop_path"), "original"),
            CommunityRating = media.CommunityRating ?? (Json.Number(entity, "vote_average") > 0 ? Json.Number(entity, "vote_average") : null),
            Cast = media.Cast is { Length: > 0 } ? media.Cast : cast.ValueKind == JsonValueKind.Array ? cast.EnumerateArray().Select(x => new DemoPerson(Json.Text(x, "name"), Json.Text(x, "character"), Image(Json.Text(x, "profile_path"), "w185"))).ToArray() : null,
            Seasons = seasons, Episodes = episodes, SeasonOverview = seasonOverview,
            Stills = stills, CollectionId = collectionId > 0 ? collectionId : null };
    }

    private string[] StillUrls(JsonElement entity, Func<string, string, string> image)
    {
        var paths = Json.Get(entity, "backdrops");
        var urls = new List<string>();
        if (paths.ValueKind == JsonValueKind.Array)
            foreach (var path in paths.EnumerateArray())
                if (path.ValueKind == JsonValueKind.String && path.GetString() is { Length: > 0 } value)
                    urls.Add(image(value, "w780"));
        if (urls.Count == 0 && Json.Text(entity, "backdrop_path") is { Length: > 0 } single)
            urls.Add(image(single, "w1280"));
        return urls.Where(url => url.Length > 0).Distinct(StringComparer.Ordinal).ToArray();
    }
    public async Task EnrichLibrary(MediaServer server, IProgress<TmdbBatchProgress>? progress, CancellationToken token)
    {
        if (!Settings.Current.Configured) throw new InvalidOperationException("请先保存 TMDB 凭据。");
        if (Interlocked.CompareExchange(ref _batchRunning, 1, 0) != 0) throw new InvalidOperationException("已有媒体库补全任务正在执行。");
        var state = new TmdbBatchProgress(0, 0, "正在读取媒体库", 0, 0, 0, 0, 0);
        void Report() { LastBatch = state; Write("batch.json", state); progress?.Report(state); }
        try
        {
            var items = new List<DemoMedia>(); var start = 0;
            while (true)
            {
                token.ThrowIfCancellationRequested();
                var page = await server.Request("browse.library", new { startIndex = start, limit = 200, recursive = true, kinds = new[] { "movie", "series" } }, token);
                var entries = Json.Get(page, "items"); if (entries.ValueKind != JsonValueKind.Array || entries.GetArrayLength() == 0) break;
                items.AddRange(entries.EnumerateArray().Select(server.Project).Where(x => x.Kind is "movie" or "series")); start += entries.GetArrayLength();
                if (entries.GetArrayLength() < 200) break;
            }
            items = items.DistinctBy(x => x.Id).ToList(); state = state with { Total = items.Count }; Report();
            foreach (var media in items)
            {
                token.ThrowIfCancellationRequested(); state = state with { CurrentTitle = media.Title }; Report();
                try
                {
                    var before = HasLink(server.Profile.Id + ":" + media.Id);
                    var result = await Enrich(media, server.Profile.Id, token);
                    var seasonCount = 0;
                    if (result.Kind == "series" && result.TmdbId is > 0)
                    {
                        var entity = await Entity("tv/" + result.TmdbId, token);
                        var allSeasons = Json.Get(entity, "seasons");
                        foreach (var s in allSeasons.ValueKind == JsonValueKind.Array ? allSeasons.EnumerateArray().ToArray() : [])
                        { await Season(result.TmdbId.Value, (int)Json.Number(s, "season_number"), token); seasonCount++; }
                    }
                    var matched = HasLink(server.Profile.Id + ":" + media.Id);
                    state = state with { Completed = state.Completed + 1, Added = state.Added + (!before && matched ? 1 : 0), Skipped = state.Skipped + (before ? 1 : 0), Unmatched = state.Unmatched + (!matched ? 1 : 0), Seasons = state.Seasons + seasonCount };
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception ex) { state = state with { Completed = state.Completed + 1, Failed = state.Failed + 1, Error = ex.Message }; }
                Report();
            }
            state = state with { CurrentTitle = "补全完成" }; Report();
        }
        catch (OperationCanceledException) { state = state with { Cancelled = true, CurrentTitle = "已取消" }; Report(); }
        finally { Interlocked.Exchange(ref _batchRunning, 0); }
    }
    public async Task Clear(CancellationToken token = default)
    {
        if (BatchRunning) throw new InvalidOperationException("请先取消正在执行的补全任务。");
        await Task.Run(() =>
        {
            lock (_linksGate)
            lock (_cacheGate)
            lock (_fileIoGate)
            lock (CacheFiles.For(_directory).Gate)
            {
                Interlocked.Increment(ref _clearGeneration);
                foreach (var path in Directory.EnumerateFiles(_directory, "*.json")) File.Delete(path);
                _cache.Clear(); _cacheOrder.Clear(); _links.Clear(); LastBatch = null;
            }
        }, token);
    }
}
