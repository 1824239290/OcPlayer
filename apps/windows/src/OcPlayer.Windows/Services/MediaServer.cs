using System.Text.Json;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Preview;

namespace OcPlayer.Windows.Services;

internal sealed record ServerProfile(string Id, string Kind, string BaseUrl, string? UserId = null, string? Token = null,
    string? ServerName = null, string? ServerVersion = null, string? UserName = null, string? ResolvedServerId = null,
    string[]? Addresses = null, string? PinnedAddress = null, string? UserAgent = null)
{
    public string[] AllAddresses => (Addresses ?? []).Append(BaseUrl).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
    public string DisplayName => string.IsNullOrWhiteSpace(ServerName) ? new Uri(BaseUrl).Authority : ServerName;
    public string DisplayKind => Kind switch { "emby" => "Emby", "fnos" => "飞牛影视", _ => "Jellyfin" };
}
internal sealed record MediaLibrary(string Id, string Name, string Artwork, string CollectionType = "", string[]? CoverPosters = null)
{
    public string DisplayType => CollectionType.ToLowerInvariant() switch
    {
        "movies" => "电影", "tvshows" => "剧集", "music" => "音乐", "musicvideos" => "MV",
        "homevideos" => "家庭视频", "boxsets" => "合集", "books" => "书籍", "photos" => "照片",
        "playlists" => "播放列表", "livetv" => "直播电视", _ => "混合内容"
    };
}
internal class ServerConnectionException(string message) : InvalidOperationException(message);
internal sealed class ServerAuthenticationException(string message) : ServerConnectionException(message);
internal sealed class ServerNotFoundException(string message) : ServerConnectionException(message);
internal sealed record EndpointStatus(string Address, long? LatencyMs, string? Error = null);

internal sealed partial class MediaServer(OcpCoreClient core, ServerProfile profile)
{
    internal static readonly JsonSerializerOptions JsonOptions = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase };
    public ServerProfile Profile { get; private set; } = RegisterImageOrigins(profile);
    public event Action<MediaServer>? AuthenticationExpired;
    public event Action<ServerProfile>? ProfileChanged;
    private BrowserCache _cache => new(Profile);
    public long CacheRevision => _cache.Revision;
    public DateTimeOffset? HomeUpdatedAt { get; private set; }
    public string? UserAvatarUrl { get; private set; }
    private DateTimeOffset _lastEndpointCheck;
    private readonly SemaphoreSlim _endpointLock = new(1);
    public List<MediaLibrary> Libraries { get; } = [];
    public List<DemoMedia> Latest { get; } = [];
    public List<DemoMedia> Resume { get; } = [];
    public List<DemoMedia> NextUp { get; } = [];
    public string? HomeWarning { get; private set; }

    public static async Task<ServerProfile> Probe(OcpCoreClient client, string address, string kind, CancellationToken token)
    {
        address = NormalizeAddress(address);
        var candidate = new ServerProfile(Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(address))), kind, address,
            UserAgent: RuntimeSettings.Current.EffectiveUserAgent);
        var info = Require(await client.CallJSONAsync("server.probe", JsonSerializer.Serialize(new { profile = candidate }, JsonOptions), token), token, "server.probe");
        var product = NullableString(info, "productName") ?? "";
        var detectedKind = product.Contains("fnOS", StringComparison.OrdinalIgnoreCase) || product.Contains("TrimMedia", StringComparison.OrdinalIgnoreCase)
            ? "fnos"
            : product.Contains("Emby", StringComparison.OrdinalIgnoreCase)
                ? "emby"
                : product.Contains("Jellyfin", StringComparison.OrdinalIgnoreCase)
                    ? "jellyfin"
                    : kind;
        var resolvedBase = detectedKind == "fnos" ? NormalizeFnOsAddress(address) : address;
        return candidate with { Kind = detectedKind, BaseUrl = resolvedBase,
            ServerName = NullableString(info, "serverName"), ServerVersion = NullableString(info, "version"), ResolvedServerId = NullableString(info, "id") };
    }
    public static string NormalizeFnOsAddress(string address)
    {
        var normalized = NormalizeAddress(address);
        var builder = new UriBuilder(normalized);
        var path = builder.Path.TrimEnd('/');
        if (path.EndsWith("/api/v1", StringComparison.OrdinalIgnoreCase)) path = path[..^7];
        else if (path.EndsWith("/api/v2", StringComparison.OrdinalIgnoreCase)) path = path[..^7];
        if (!path.EndsWith("/v", StringComparison.OrdinalIgnoreCase)) path += "/v";
        builder.Path = path;
        return builder.Uri.AbsoluteUri.TrimEnd('/');
    }
    private async Task<EndpointStatus> ProbeEndpoint(string address, string kind, string? resolvedServerId, CancellationToken token)
    {
        var watch = System.Diagnostics.Stopwatch.StartNew();
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token); timeout.CancelAfter(TimeSpan.FromSeconds(8));
            var found = await Probe(core, address, kind, timeout.Token);
            if (resolvedServerId is { Length: > 0 } id && found.ResolvedServerId != id)
                return new EndpointStatus(address, null, "地址属于另一台服务器");
            return new EndpointStatus(address, watch.ElapsedMilliseconds);
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested) { return new EndpointStatus(address, null, "超时"); }
        catch (ServerConnectionException ex) { return new EndpointStatus(address, null, ex.Message); }
    }
    public async Task<EndpointStatus[]> CheckEndpoints(CancellationToken token)
    {
        var snapshot = Profile;
        return await Task.WhenAll(snapshot.AllAddresses.Select(address => ProbeEndpoint(address, snapshot.Kind, snapshot.ResolvedServerId, token)));
    }
    public async Task SelectEndpoint(CancellationToken token, string? exclude = null)
    {
        await _endpointLock.WaitAsync(token);
        try
        {
            var snapshot = Profile;
            if (snapshot.PinnedAddress is { } pinned) { UpdateProfile(snapshot with { BaseUrl = pinned }); return; }
            var candidates = snapshot.AllAddresses.Where(x => x != exclude).ToArray();
            EndpointStatus? best = null;
            if (candidates.Length > 0)
            {
                var race = CancellationTokenSource.CreateLinkedTokenSource(token);
                var allProbes = candidates.Select(address => ProbeEndpoint(address, snapshot.Kind, snapshot.ResolvedServerId, race.Token)).ToArray();
                var probes = allProbes.ToList();
                var reachable = new List<EndpointStatus>();
                DateTimeOffset? graceDeadline = null;
                try
                {
                    while (probes.Count > 0 && !token.IsCancellationRequested)
                    {
                        Task<EndpointStatus> finished;
                        if (graceDeadline is { } deadline)
                        {
                            var remaining = deadline - DateTimeOffset.UtcNow;
                            if (remaining <= TimeSpan.Zero) break;
                            using var delayCts = CancellationTokenSource.CreateLinkedTokenSource(token);
                            var delay = Task.Delay(remaining, delayCts.Token);
                            var winner = await Task.WhenAny(probes.Cast<Task>().Append(delay));
                            delayCts.Cancel();
                            if (ReferenceEquals(winner, delay)) break;
                            finished = (Task<EndpointStatus>)winner;
                        }
                        else
                        {
                            finished = await Task.WhenAny(probes);
                        }
                        probes.Remove(finished);
                        if (finished.IsCompletedSuccessfully && finished.Result.LatencyMs is not null)
                        {
                            reachable.Add(finished.Result);
                            // Give other endpoints a brief grace window to beat this latency without waiting 8s on dead LAN IPs.
                            graceDeadline ??= DateTimeOffset.UtcNow.AddMilliseconds(150);
                        }
                        else if (finished.IsFaulted && finished.Exception is { } ex)
                        {
                            AppDiagnostics.Write("debug", "端点探测异常：" + ex.GetBaseException().Message);
                        }
                    }
                }
                finally
                {
                    try { race.Cancel(); } catch (ObjectDisposedException) { }
                    _ = Task.WhenAll(allProbes).ContinueWith(t =>
                    {
                        if (t.IsFaulted && t.Exception is { } ex)
                            AppDiagnostics.Write("debug", "端点探测取消后异常：" + ex.GetBaseException().Message);
                        race.Dispose();
                    }, CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
                }
                token.ThrowIfCancellationRequested();
                best = reachable.OrderBy(x => x.LatencyMs).FirstOrDefault();
            }
            _lastEndpointCheck = DateTimeOffset.UtcNow;
            var current = Profile;
            if (best is not null && current.PinnedAddress is null && current.AllAddresses.Contains(best.Address))
                UpdateProfile(current with { Addresses = current.AllAddresses, BaseUrl = best.Address });
        }
        finally { _endpointLock.Release(); }
    }
    internal static string AddressHash(string address) =>
        Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(NormalizeAddress(address))));

    private static ServerProfile RegisterImageOrigins(ServerProfile profile)
    {
        if (profile.Kind == "fnos" && !string.IsNullOrWhiteSpace(profile.Token))
        {
            foreach (var address in profile.AllAddresses)
            {
                try
                {
                    var normalized = NormalizeFnOsAddress(address);
                    if (Uri.TryCreate(normalized, UriKind.Absolute, out var origin))
                    {
                        var prefix = origin.AbsolutePath.TrimEnd('/') + "/api/v1/sys/img/";
                        ImageDiskCache.RegisterOriginAuthorization(origin, profile.Token, prefix);
                    }
                }
                catch (ArgumentException) { }
            }
        }
        return profile;
    }
    internal void EnsureImageOrigins() => RegisterImageOrigins(Profile);
    public void UpdateProfile(ServerProfile value) { Profile = RegisterImageOrigins(value); ProfileChanged?.Invoke(value); }
    public async Task RefreshAvatar(CancellationToken token)
    {
        var info = await Request("server.avatarTag", token: token);
        var tag = NullableString(info, "tag");
        if (tag is null) { UserAvatarUrl = null; return; }
        var result = await Request("server.userImageURL", new { tag }, token);
        var url = NullableString(result, "url");
        UserAvatarUrl = url is null ? null : url + (url.Contains('?') ? "&" : "?") + "api_key=" + Uri.EscapeDataString(Profile.Token ?? "");
    }
    public async Task<bool> RestoreHome(CancellationToken token = default)
    {
        RegisterImageOrigins(Profile);
        if (await _cache.ReadAsync<HomeSnapshot>("home", token) is not { } cached) return false;
        token.ThrowIfCancellationRequested();
        ApplyHome(cached.Value); RefreshCachedProgress(); HomeUpdatedAt = cached.SavedAt; HomeWarning = $"正在显示缓存内容 · 更新于 {cached.SavedAt.LocalDateTime:g}"; return true;
    }
    private sealed record HomeSnapshot(MediaLibrary[] Libraries, DemoMedia[] Latest, DemoMedia[] Resume, DemoMedia[] NextUp);
    private void ApplyHome(HomeSnapshot value)
    {
        Libraries.Clear(); Libraries.AddRange(value.Libraries); Latest.Clear(); Latest.AddRange(value.Latest);
        Resume.Clear(); Resume.AddRange(value.Resume); NextUp.Clear(); NextUp.AddRange(value.NextUp);
    }
    public void HomeRefreshFailed(string error) => HomeWarning = error + (HomeUpdatedAt is { } time ? $" · 显示缓存内容，更新于 {time.LocalDateTime:g}" : "");

    public static string NormalizeAddress(string address)
    {
        address = address.Trim();
        if (address.Length == 0) throw new ArgumentException("请输入服务器地址。");
        if (!address.Contains("://", StringComparison.Ordinal)) address = "http://" + address;
        if (!Uri.TryCreate(address, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https") || string.IsNullOrEmpty(uri.Host))
            throw new ArgumentException("请输入有效的 HTTP 或 HTTPS 服务器地址。");
        if (!string.IsNullOrEmpty(uri.UserInfo) || !string.IsNullOrEmpty(uri.Query) || !string.IsNullOrEmpty(uri.Fragment))
            throw new ArgumentException("请填写服务器根地址（可包含反向代理路径），不要包含账号、查询参数或 # 片段。");
        return uri.AbsoluteUri.TrimEnd('/');
    }

    public static async Task<MediaServer> Connect(OcpCoreClient core, string address, string kind, string username, string password,
        CancellationToken token, Action<string>? status = null)
    {
        address = NormalizeAddress(address);
        status?.Invoke("正在检测服务器…");
        ServerProfile detected;
        try { detected = await Probe(core, address, kind, token); }
        catch (ServerConnectionException)
        { detected = new ServerProfile("", kind, address); status?.Invoke("公共探测不可用，尝试按所选类型验证账号…"); }
        status?.Invoke("正在验证账号…");
        var profile = await Login(core, address, detected.Kind, username, password, token);
        profile = profile with { ServerName = detected.ServerName, ServerVersion = detected.ServerVersion, ResolvedServerId = detected.ResolvedServerId };
        var server = new MediaServer(core, profile);
        status?.Invoke("正在读取媒体库…");
        // browse.home returns success even when individual endpoints fail.
        // A libraries failure must not activate an unusable account.
        await server.Refresh(token);
        status?.Invoke("正在读取服务器信息…");
        try
        {
            var info = await server.Request("server.probe", token: token);
            profile = profile with { ServerName = NullableString(info, "serverName"), ServerVersion = NullableString(info, "version"), ResolvedServerId = NullableString(info, "id") };
        }
        catch (ServerConnectionException) { /* Some proxies deny the public info endpoint; the authenticated library is already verified. */ }
        token.ThrowIfCancellationRequested();
        // Copy the verified catalog without a second network load.
        return new MediaServer(core, profile) { HomeWarning = server.HomeWarning, HomeUpdatedAt = server.HomeUpdatedAt, UserAvatarUrl = server.UserAvatarUrl }.CopyCatalog(server);
    }

    private MediaServer CopyCatalog(MediaServer source)
    {
        Libraries.AddRange(source.Libraries); Latest.AddRange(source.Latest); Resume.AddRange(source.Resume); NextUp.AddRange(source.NextUp);
        return this;
    }

    public static async Task<ServerProfile> Login(OcpCoreClient core, string address, string kind, string username, string password, CancellationToken token)
    {
        address = kind == "fnos" ? NormalizeFnOsAddress(address) : NormalizeAddress(address);
        if (kind is not ("jellyfin" or "emby" or "fnos")) throw new ArgumentException("请选择 Jellyfin、Emby 或飞牛影视。");
        if (string.IsNullOrWhiteSpace(username)) throw new ArgumentException("请输入用户名。");
        var profile = new ServerProfile(Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(address))), kind, address);
        var arguments = JsonSerializer.Serialize(new { profile, username, password }, JsonOptions);
        var data = Require(await core.CallJSONAsync("server.login", arguments, token), token, "server.login");
        var userId = data.GetProperty("userId").GetString();
        return profile with { Id = profile.Id + ":" + userId, Token = data.GetProperty("token").GetString(), UserId = userId, UserName = NullableString(data, "userName") ?? username };
    }

    public async Task<JsonElement> Request(string method, object? arguments = null, CancellationToken token = default)
    {
        var started = (DateTimeOffset.UtcNow - DateTimeOffset.UnixEpoch).TotalSeconds;
        if (Profile.PinnedAddress is null && Profile.AllAddresses.Length > 1 && DateTimeOffset.UtcNow - _lastEndpointCheck > TimeSpan.FromMinutes(1))
            await SelectEndpoint(token);
        var node = arguments is null
            ? new System.Text.Json.Nodes.JsonObject()
            : JsonSerializer.SerializeToNode(arguments, JsonOptions)?.AsObject() ?? new System.Text.Json.Nodes.JsonObject();
        node["profile"] = JsonSerializer.SerializeToNode(Profile with { UserAgent = RuntimeSettings.Current.EffectiveUserAgent }, JsonOptions);
        var response = await core.CallJSONAsync(method, node.ToJsonString(), token);
        if (!response.Ok && response.Code is 1521 or 1522 or 1523 && Profile.PinnedAddress is null && Profile.AllAddresses.Length > 1
            && (method.StartsWith("browse.") || method is "playback.info" or "media.fileInfo" or "server.avatarTag"))
        {
            var failed = Profile.BaseUrl;
            await SelectEndpoint(token, failed);
            if (Profile.BaseUrl != failed)
            {
                node["profile"] = JsonSerializer.SerializeToNode(Profile with { UserAgent = RuntimeSettings.Current.EffectiveUserAgent }, JsonOptions);
                response = await core.CallJSONAsync(method, node.ToJsonString(), token);
            }
        }
        if (!response.Ok && response.Code == 2001 && !string.IsNullOrEmpty(Profile.Token)) AuthenticationExpired?.Invoke(this);
        var result = Require(response, token, method);
        // browse.home 即使四路全失败也会 ok=true 并把错误收在 failures 字段里，
        // 其宿主可达判定放在 Refresh 内（至少一路成功才唤醒失败图片视图）。
        if (method != "browse.home")
            ImageDiskCache.MarkHostReachable(Profile.BaseUrl);
        if ((method is "server.markPlayed" or "server.markUnplayed") && result.TryGetProperty("playState", out var state))
            PlaybackSession.Require(await core.CallAsync("cache.updatePlayState", new { tenantId = ProgressTenant,
                itemId = node["itemId"]!.GetValue<string>(), state, now = (DateTimeOffset.UtcNow - DateTimeOffset.UnixEpoch).TotalSeconds }, token));
        return await ReconcileResponse(method, result, started, token);
    }

    private static JsonElement Require(OcpResponse response, CancellationToken token, string? method = null)
    {
        token.ThrowIfCancellationRequested();
        if (response.Ok) return response.Data;
        var isEndpointDiscovery = method is "server.probe" or "server.login" or "server.loginQuickConnect"
            or "server.quickConnect.initiate" or "server.quickConnect.state" or "server.quickConnect.wait";
        if (response.Code == 2004 && !isEndpointDiscovery)
            throw new ServerNotFoundException("该内容在服务器上已不存在或已被删除。");
        var message = response.Code switch
        {
            2001 or 2003 => "账号验证失败，请检查用户名、密码和账号权限。",
            1521 => "服务器响应超时，请检查网络后重试。",
            1522 or 1523 => "无法连接服务器，请检查地址、端口和网络。",
            2004 or 1514 => "服务器地址没有返回有效的媒体服务，请检查地址和反向代理路径。",
            _ => "服务器请求失败：" + response.Message
        };
        if (response.Code is 2001 or 2003) throw new ServerAuthenticationException(message);
        throw new ServerConnectionException(message);
    }

    public async Task Refresh(CancellationToken token)
    {
        var cacheRevision = CacheRevision;
        var home = await Request("browse.home", token: token);
        var failures = home.TryGetProperty("failures", out var failed) && failed.ValueKind == JsonValueKind.Object ? failed.EnumerateObject().ToArray() : [];
        if (failed.ValueKind == JsonValueKind.Object && failed.TryGetProperty("libraries", out var libraryFailure) && Libraries.Count == 0)
            throw new ServerConnectionException("无法读取媒体库，请检查账号权限或重新登录。" + libraryFailure);
        var libraries = home.GetProperty("libraries").EnumerateArray().Select(library =>
        {
            var id = String(library, "id");
            return new MediaLibrary(id, String(library, "name"), Image(id, "Primary", NullableString(library, "primaryImageTag")), String(library, "collectionType"));
        }).ToArray();
        DemoMedia[] Section(string key) => home.GetProperty(key) is { ValueKind: JsonValueKind.Array } items ? items.EnumerateArray().Select(Project).ToArray() : [];
        var latest = Section("latest");
        var resume = Section("resume");
        var next = Section("nextUp");
        // Match macOS: only supplement libraries without their own Primary image.
        // Keep lookup bounded to two libraries, twelve entries and four collections.
        using var coverSlots = new SemaphoreSlim(2);
        libraries = await Task.WhenAll(libraries.Select(async library =>
        {
            if (library.Artwork.Length > 0) return library;
            await coverSlots.WaitAsync(token);
            try { return library with { CoverPosters = await LibraryCoverPosters(library, token) }; }
            catch (ServerConnectionException) { return library; } // Optional artwork retries on the next refresh.
            finally { coverSlots.Release(); }
        }));
        token.ThrowIfCancellationRequested();
        bool Failed(string key) => failures.Any(x => x.Name == key);
        if (!Failed("libraries") || !Failed("latest") || !Failed("resume") || !Failed("nextUp"))
            ImageDiskCache.MarkHostReachable(Profile.BaseUrl);
        if (!Failed("libraries")) { Libraries.Clear(); Libraries.AddRange(libraries); }
        if (!Failed("latest")) { Latest.Clear(); Latest.AddRange(latest); }
        if (!Failed("resume")) { Resume.Clear(); Resume.AddRange(resume); }
        if (!Failed("nextUp")) { NextUp.Clear(); NextUp.AddRange(next); }
        NextUp.RemoveAll(x => Resume.Any(y => y.Id == x.Id));
        RefreshCachedProgress();
        HomeUpdatedAt = DateTimeOffset.UtcNow;
        await _cache.SaveAsync("home", new HomeSnapshot(Libraries.ToArray(), Latest.ToArray(), Resume.ToArray(), NextUp.ToArray()), cacheRevision);
        try { await RefreshAvatar(token); } catch (ServerConnectionException) { }
        HomeWarning = failures.Length > 0 ? "部分首页栏目加载失败（" + string.Join("、", failures.Select(x => x.Name switch { "resume" => "继续观看", "latest" => "最近添加", "nextUp" => "接下来看", _ => x.Name })) + "），可点击刷新重试。" : null;
    }

    private async Task<string[]> LibraryCoverPosters(MediaLibrary library, CancellationToken token)
    {
        async Task<JsonElement[]> Items(string parentId, int limit, bool recursive)
        {
            var page = await Request("browse.library", new { parentId, startIndex = 0, limit, recursive,
                sort = new { field = "name", ascending = true } }, token);
            return page.GetProperty("items").EnumerateArray().ToArray();
        }
        string[] Posters(IEnumerable<JsonElement> items) => items
            .Select(item => Image(String(item, "id"), "Primary", NullableString(item, "primaryImageTag")))
            .Where(url => url.Length > 0).Select(url => ResizeImage(url, 720)).Take(4).ToArray();

        var top = await Items(library.Id, 12, true);
        if (!library.CollectionType.Equals("boxsets", StringComparison.OrdinalIgnoreCase)) return Posters(top);

        // Collections often have no image themselves. Take turns across their
        // members so the collage represents several collections, as on macOS.
        var collections = new List<string[]>();
        foreach (var collection in top.Where(item => String(item, "kind") == "boxSet").Take(4))
        {
            try { collections.Add(Posters((await Items(String(collection, "id"), 4, false)).Take(4))); }
            catch (ServerConnectionException) { /* Still use the other collections' posters. */ }
        }
        var posters = new List<string>();
        for (var index = 0; index < 4 && posters.Count < 4; index++)
            foreach (var collection in collections.Where(x => x.Length > index))
            {
                posters.Add(collection[index]);
                if (posters.Count == 4) break;
            }
        return posters.ToArray();
    }

    public async Task<DemoMedia[]> Browse(string? libraryId, string query, LibrarySortSettings settings, CancellationToken token)
    {
        return (await BrowsePage(libraryId, query, settings, 0, token)).Items;
    }
    private static string BrowseKey(string? libraryId, string query, LibrarySortSettings settings) => "browse:" + JsonSerializer.Serialize(new { libraryId, query, settings });
    public async Task<(BrowserPage Value, DateTimeOffset SavedAt)?> CachedBrowse(string? libraryId, string query, LibrarySortSettings settings, CancellationToken token = default) =>
        await _cache.ReadAsync<BrowserPage>(BrowseKey(libraryId, query, settings), token) is { } cached
            ? (cached.Value with { Items = ApplyProgress(cached.Value.Items) }, cached.SavedAt) : null;
    public Task CacheBrowse(string? libraryId, string query, LibrarySortSettings settings, BrowserPage page, long? revision = null) => _cache.SaveAsync(BrowseKey(libraryId, query, settings), page, revision);
    public async Task<BrowserPage> BrowsePage(string? libraryId, string query, LibrarySortSettings settings, int start, CancellationToken token, bool collection = false)
    {
        const int limit = 60;
        var type = Libraries.FirstOrDefault(x => x.Id == libraryId)?.CollectionType;
        string[] kinds = collection ? [] : type switch { "movies" => ["movie"], "tvshows" => ["series"], _ => libraryId is null ? ["movie", "series"] : [] };
        var page = await Request("browse.library", new { parentId = libraryId, searchTerm = query,
            startIndex = start, limit, recursive = !collection, kinds,
            sort = new { field = settings.Field, ascending = settings.Ascending },
            watchState = settings.WatchState }, token);
        var items = page.GetProperty("items").EnumerateArray().Select(Project).ToArray();
        int? total = page.TryGetProperty("totalRecordCount", out var count) && count.ValueKind == JsonValueKind.Number ? count.GetInt32() : null;
        return new BrowserPage(items, start, total, items.Length > 0 && (total is { } n ? start + items.Length < n : items.Length == limit));
    }

    public async Task<DemoMedia[]> RandomBackdrops(CancellationToken token)
    {
        var items = await Request("browse.random", new { limit = 24 }, token);
        return items.EnumerateArray().Select(Project).Where(x => x.BackdropArtwork.Length > 0).ToArray();
    }

    internal static string AmbientImage(string source)
        => ResizeImage(source, 800);

    internal static string DetailImage(string source)
        => ResizeImage(source, 1600);

    private static string ResizeImage(string source, int width)
    {
        if (!Uri.TryCreate(source, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https")) return source;
        if (uri.Host.Equals("image.tmdb.org", StringComparison.OrdinalIgnoreCase)) return source;
        var builder = new UriBuilder(uri);
        var widthKey = uri.AbsolutePath.Contains("/api/v1/sys/img/", StringComparison.OrdinalIgnoreCase) ? "w" : "maxWidth";
        var query = builder.Query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries)
            .Where(x => !x.Split('=', 2)[0].Equals(widthKey, StringComparison.OrdinalIgnoreCase));
        builder.Query = string.Join("&", query.Append($"{widthKey}={width}"));
        return builder.Uri.AbsoluteUri;
    }

    public async Task<DemoMedia?> CachedDetail(DemoMedia media, string? seasonId = null, CancellationToken token = default) =>
        (await _cache.ReadAsync<DemoMedia>("detail:" + media.Id + ":" + seasonId, token))?.Value is { } cached ? ApplyProgress([cached])[0] : null;
    public Task CacheDetail(DemoMedia input, DemoMedia value, long revision, string? seasonId = null) =>
        _cache.SaveAsync("detail:" + input.Id + ":" + seasonId, value with { DetailWarning = null }, revision);
    public async Task<DemoMedia> Detail(DemoMedia media, CancellationToken token, string? seasonId = null, bool cacheResult = true, bool includeSimilar = true)
    {
        var key = "detail:" + media.Id + ":" + seasonId;
        var cacheRevision = CacheRevision;
        try
        {
            var value = await FetchDetail(media, token, seasonId, includeSimilar);
            if (cacheResult) await _cache.SaveAsync(key, value, cacheRevision);
            return value;
        }
        catch (ServerNotFoundException)
        {
            await PurgeDeletedItem(media.Id, CancellationToken.None);
            AppDiagnostics.Write("info", "详情请求返回 404，条目已在服务端删除并清理本地缓存：" + media.Id);
            throw;
        }
        catch (ServerConnectionException ex) when (ex is not ServerAuthenticationException and not ServerNotFoundException)
        {
            if (await CachedDetail(media, seasonId, token) is { } cached)
            {
                AppDiagnostics.Write("warning", "详情请求失败，沿用缓存并合并本地进度：" + ex.Message);
                return cached with { DetailWarning = null };
            }
            throw;
        }
    }
    public async Task<DemoMedia[]> Similar(DemoMedia media, CancellationToken token)
    {
        if (media.Kind == "boxSet") return [];
        var similar = await Request("browse.similar", new { itemId = media.Id, limit = 12 }, token);
        return similar.GetProperty("items").EnumerateArray().Select(Project).ToArray();
    }
    private async Task<DemoMedia> FetchDetail(DemoMedia media, CancellationToken token, string? seasonId, bool includeSimilar)
    {
        var detail = await Request("browse.detail", new { itemId = media.Id }, token);
        var projected = Project(detail);
        var entry = projected;
        if (entry.Kind is "episode" or "season")
        {
            var seriesId = entry.SeriesId ?? media.SeriesId;
            if (string.IsNullOrEmpty(seriesId)) throw new InvalidOperationException("服务器未返回此条目所属的剧集，无法加载剧集详情。");
            seasonId ??= entry.Kind == "season" ? entry.Id : entry.SeasonId ?? media.SeasonId;
            projected = Project(await Request("browse.detail", new { itemId = seriesId }, token));
        }
        var similarTask = includeSimilar && projected.Kind != "boxSet" ? Similar(projected, token) : null;
        _ = similarTask?.ContinueWith(t => _ = t.Exception, TaskContinuationOptions.OnlyOnFaulted);
        if (projected.Kind == "series")
        {
            var seasons = await Request("browse.seasons", new { seriesId = projected.Id, limit = 500 }, token);
            var choices = seasons.EnumerateArray().Select(item => new DemoSeason(String(item, "id"), String(item, "name"),
                item.TryGetProperty("seasonNumber", out var number) && number.ValueKind == JsonValueKind.Number ? number.GetInt32() : null,
                String(item, "overview"), Project(item).IsPlayed,
                item.TryGetProperty("playState", out var state) && state.ValueKind == JsonValueKind.Object && state.TryGetProperty("unplayedCount", out var unplayed) && unplayed.ValueKind == JsonValueKind.Number ? unplayed.GetInt32() : null)).ToArray();
            if (seasonId is null && entry.Kind == "episode")
                seasonId = choices.FirstOrDefault(x => x.Number == (entry.SeasonNumber ?? media.SeasonNumber))?.Id;
            var preferred = Resume.Concat(NextUp).FirstOrDefault(x => x.SeriesId == projected.Id && (seasonId is null || x.SeasonId == seasonId));
            seasonId ??= preferred?.SeasonId ?? choices.FirstOrDefault(x => x.Number == preferred?.SeasonNumber)?.Id;
            seasonId ??= choices.Where(x => x.Number != 0).FirstOrDefault(x => !x.Played && x.UnplayedCount != 0)?.Id
                ?? choices.FirstOrDefault(x => x.Number != 0)?.Id ?? choices.FirstOrDefault()?.Id;
            var rawEpisodes = new List<JsonElement>();
            var seenEpisodeIds = new HashSet<string>(StringComparer.Ordinal);
            while (true)
            {
                var batch = await Request("browse.episodes", new { seriesId = projected.Id, seasonId, startIndex = rawEpisodes.Count, limit = 500 }, token);
                var batchItems = batch.EnumerateArray().ToArray();
                if (batchItems.Length == 0) break;
                var added = 0;
                foreach (var batchItem in batchItems)
                {
                    if (seenEpisodeIds.Add(String(batchItem, "id")))
                    {
                        rawEpisodes.Add(batchItem);
                        added++;
                    }
                }
                if (added == 0 || batchItems.Length < 500) break;
            }
            var items = rawEpisodes.Select(item =>
            {
                var episode = Project(item);
                return new DemoEpisode(episode.EpisodeNumber ?? 0, episode.Title, episode.StillArtwork.Length > 0 ? episode.StillArtwork : episode.Artwork,
                    MediaId: episode.Id, SeasonNumber: episode.SeasonNumber ?? 1,
                    Progress: episode.Progress, DurationSeconds: episode.DurationSeconds, Played: episode.Played, Overview: episode.Description);
            }).OrderBy(x => x.Number).ToArray();
            // Match the server identity first: episode numbers can repeat across seasons.
            var selected = entry.Kind == "episode" ? items.FirstOrDefault(x => x.MediaId == entry.Id) : null;
            if (entry.Kind == "episode" && selected is null)
                throw new InvalidOperationException("此集不在服务器返回的季中，请刷新后重试。");
            if (selected is not null && entry.Kind == "episode")
            {
                var index = Array.IndexOf(items, selected);
                selected = selected with { Progress = entry.Progress, Played = entry.Played,
                    DurationSeconds = entry.DurationSeconds > 0 ? entry.DurationSeconds : selected.DurationSeconds };
                items[index] = selected;
            }
            selected ??= items.FirstOrDefault(x => x.MediaId == preferred?.Id) ?? items.FirstOrDefault(x => x.Progress is > 0 and < 100)
                ?? items.FirstOrDefault(x => !x.IsPlayed) ?? items.FirstOrDefault();
            projected = projected with { Seasons = choices, SelectedSeasonId = seasonId, Episodes = items,
                SeasonNumber = choices.FirstOrDefault(x => x.Id == seasonId)?.Number,
                DurationSeconds = selected is { DurationSeconds: > 0 } ? selected.DurationSeconds : projected.DurationSeconds,
                EpisodeNumber = selected?.Number, EpisodeLabel = selected is null ? null : $"S{selected.SeasonNumber}E{selected.Number}",
                SeasonOverview = choices.FirstOrDefault(x => x.Id == seasonId)?.Overview };
        }
        if (projected.Kind == "boxSet")
        {
            var members = await BrowsePage(projected.Id, "", new LibrarySortSettings(), 0, token, collection: true);
            projected = projected with { Members = members.Items, MemberCount = members.TotalCount };
        }
        else if (similarTask is not null)
        {
            try
            {
                projected = projected with { Similar = await similarTask };
            }
            catch (ServerConnectionException ex) when (ex is not ServerAuthenticationException) { projected = projected with { DetailWarning = "类似推荐加载失败，可刷新重试。" }; }
        }
        return projected;
    }

    public async Task<DemoEpisode> SetEpisodeWatched(DemoEpisode episode, bool watched, CancellationToken token)
    {
        if (!episode.Available || string.IsNullOrEmpty(episode.MediaId))
            throw new InvalidOperationException("此集尚未入库，无法更新观看状态。");
        await Request(watched ? "server.markPlayed" : "server.markUnplayed", new { itemId = episode.MediaId }, token);
        return episode with { Progress = watched ? 100 : 0, Played = watched };
    }

    public async Task<PlaybackSource> Resolve(DemoMedia media, int episode, CancellationToken token, int attempt = 0)
    {
        var selectedEpisode = media.Kind == "series" ? media.Episodes?.FirstOrDefault(x => x.Number == episode) : null;
        var id = media.Kind == "series" ? selectedEpisode?.MediaId : media.Id;
        if (string.IsNullOrEmpty(id)) throw new InvalidOperationException("没有可播放的分集。");
        // Resume belongs to the selected episode, never to the series or another season.
        var detailTask = media.Kind == "series" ? Request("browse.detail", new { itemId = id }, token) : null;
        var infoTask = Request("playback.info", new { itemId = id }, token);
        _ = infoTask.ContinueWith(t => _ = t.Exception, TaskContinuationOptions.OnlyOnFaulted);
        JsonElement? detailPayload = detailTask is not null ? await detailTask : (JsonElement?)null;
        var playbackMedia = detailPayload is { } detailJson ? Project(detailJson) : media;
        var series = media.Kind == "series" ? media : null;
        var seriesTask = series is null && playbackMedia.Kind == "episode" && !string.IsNullOrEmpty(playbackMedia.SeriesId)
            ? Request("browse.detail", new { itemId = playbackMedia.SeriesId }, token) : null;
        _ = seriesTask?.ContinueWith(t => _ = t.Exception, TaskContinuationOptions.OnlyOnFaulted);
        JsonElement info;
        try { info = await infoTask; }
        catch (ServerConnectionException ex) when (ex is not ServerAuthenticationException)
        { info = JsonSerializer.SerializeToElement(new { mediaSources = new[] { new { id = (string?)null } }, playSessionId = (string?)null }); }
        if (seriesTask is not null)
        {
            try { series = Project(await seriesTask); }
            catch (InvalidOperationException) { /* Optional series identity must not prevent playback. */ }
        }
        var sources = info.GetProperty("mediaSources").EnumerateArray().OrderByDescending(x =>
            x.TryGetProperty("supportsDirectPlay", out var direct) && direct.ValueKind == JsonValueKind.True ? 2 :
            x.TryGetProperty("supportsDirectStream", out var stream) && stream.ValueKind == JsonValueKind.True ? 1 : 0).ToArray();
        if (sources.Length == 0) sources = [JsonSerializer.SerializeToElement(new { id = (string?)null })];
        if (attempt >= sources.Length) throw new InvalidOperationException("已尝试全部可用媒体源，请检查网络或重试。");
        var source = sources[attempt];
        var sourceId = NullableString(source, "id"); var sessionId = NullableString(info, "playSessionId");
        var url = await Request("server.streamURL", new { itemId = id, mediaSourceId = sourceId, playSessionId = sessionId }, token);
        var headers = new Dictionary<string, string> { ["User-Agent"] = RuntimeSettings.Current.EffectiveUserAgent };
        if (Profile.Kind == "fnos" && !string.IsNullOrWhiteSpace(Profile.Token))
            headers["Authorization"] = Profile.Token;
        var effectiveDuration = Number(source, "runTimeSeconds") > 0 ? Number(source, "runTimeSeconds")
            : playbackMedia.DurationSeconds > 0 ? playbackMedia.DurationSeconds : selectedEpisode?.DurationSeconds ?? 0;
        double resumeSeconds;
        if (detailPayload is { } resolvedDetail)
        {
            if (resolvedDetail.TryGetProperty("playState", out var playState) && playState.ValueKind == JsonValueKind.Object)
                resumeSeconds = PlayStatePositionSeconds(playState, effectiveDuration);
            else
                resumeSeconds = selectedEpisode is { IsPlayed: false, Progress: > 0 and < 100 } && effectiveDuration > 0
                    ? effectiveDuration * selectedEpisode.Progress / 100 : 0;
        }
        else
        {
            resumeSeconds = playbackMedia.IsPlayed || playbackMedia.Progress >= 100 ? 0 : effectiveDuration * playbackMedia.Progress / 100;
        }
        AppDiagnostics.Write("info", $"解析播放源：item={id} kind={media.Kind} ep={episode} resume={resumeSeconds:F2}s duration={effectiveDuration:F2}s progress={playbackMedia.Progress:F2}%");
        return new PlaybackSource(id, media.Title, url.GetProperty("url").GetString()!, Profile.Id + ":" + Profile.UserId,
            resumeSeconds,
            HttpHeaders: headers,
            Report: new PlaybackReport(JsonSerializer.SerializeToElement(Profile, JsonOptions), id, sourceId, sessionId),
            Metadata: new PlaybackMetadata(NullableString(source, "path") ?? NullableString(source, "name") ?? playbackMedia.Title,
                source.TryGetProperty("size", out var size) && size.TryGetInt64Safe(out var bytes) ? bytes : null,
                effectiveDuration,
                playbackMedia.SeriesTitle ?? series?.Title ?? playbackMedia.Title, series?.OriginalTitle ?? playbackMedia.OriginalTitle,
                playbackMedia.EpisodeNumber, playbackMedia.SeasonNumber, playbackMedia.Kind == "movie" ? playbackMedia.TmdbId : null,
                series?.TmdbId, playbackMedia.Kind == "movie"));
    }

    public async Task<(DemoMedia Media, int Episode)?> NextEpisode(DemoMedia media, int episode, CancellationToken token)
    {
        if (media.Kind != "series" || media.SeasonNumber == 0) return null;
        if (media.Episodes?.Where(x => x.Available && x.SeasonNumber != 0 && x.Number > episode).OrderBy(x => x.Number).FirstOrDefault() is { } next)
            return (media, next.Number);
        var currentSeason = media.SeasonNumber ?? media.Seasons?.FirstOrDefault(x => x.Id == media.SelectedSeasonId)?.Number ?? 1;
        foreach (var season in (media.Seasons ?? []).Where(x => x.Number > currentSeason).OrderBy(x => x.Number))
        {
            var detail = await Detail(media, token, season.Id);
            if (detail.Episodes?.Where(x => x.Available && x.SeasonNumber != 0).OrderBy(x => x.Number).FirstOrDefault() is { } first) return (detail, first.Number);
        }
        return null;
    }

    // Episode Primary/Thumb images are stills. Portrait cards use the series Primary poster.
    public async Task<string> Poster(DemoMedia media, CancellationToken token)
    {
        if (media.Kind is not ("episode" or "season")) return media.Artwork;
        if (media.SeriesId is not { Length: > 0 } seriesId) return "";
        var cached = await CachedDetail(media, token: token);
        if (cached is { Kind: "series", Artwork.Length: > 0 }) return cached.Artwork;
        return Project(await Request("browse.detail", new { itemId = seriesId }, token)).Artwork;
    }

    internal static double PlayStateProgress(JsonElement playState, double durationSeconds)
    {
        if (playState.ValueKind != JsonValueKind.Object) return 0;
        if (playState.TryGetProperty("played", out var played) && played.ValueKind == JsonValueKind.True) return 100;
        var percentage = Number(playState, "percentage");
        if (percentage > 0) return Math.Clamp(percentage * 100, 0, 100);
        var position = Number(playState, "positionSeconds");
        return position > 0 && durationSeconds > 0 ? Math.Clamp(position / durationSeconds * 100, 0, 100) : 0;
    }

    internal static double PlayStatePositionSeconds(JsonElement playState, double durationSeconds)
    {
        if (playState.ValueKind != JsonValueKind.Object) return 0;
        if (playState.TryGetProperty("played", out var played) && played.ValueKind == JsonValueKind.True) return 0;
        var position = Number(playState, "positionSeconds");
        if (position > 0) return durationSeconds > 0 ? Math.Min(position, durationSeconds) : position;
        var percentage = Number(playState, "percentage");
        return percentage is > 0 and < 1 && durationSeconds > 0 ? durationSeconds * percentage : 0;
    }

    public DemoMedia Project(JsonElement item)
    {
        var id = String(item, "id"); var kind = String(item, "kind");
        var duration = Number(item, "runtimeSeconds");
        var hasPlayState = item.TryGetProperty("playState", out var play) && play.ValueKind == JsonValueKind.Object;
        var isPlayed = hasPlayState && play.TryGetProperty("played", out var played) && played.ValueKind == JsonValueKind.True;
        var progress = hasPlayState ? PlayStateProgress(play, duration) : 0;
        var artwork = Image(id, "Primary", NullableString(item, "primaryImageTag"), 720);
        var ownBackdropTag = NullableString(item, "backdropImageTag");
        var parentBackdropTag = NullableString(item, "parentBackdropImageTag");
        var backdropOwner = NullableString(item, "parentBackdropItemID") ?? NullableString(item, "seriesID") ?? id;
        var backdrop = ownBackdropTag is not null
            ? Image(id, "Backdrop", ownBackdropTag, 1280)
            : Image(backdropOwner, "Backdrop", parentBackdropTag, 1280);
        var logoOwner = NullableString(item, "parentLogoItemID");
        var logo = Image(string.IsNullOrWhiteSpace(logoOwner) ? id : logoOwner, "Logo", NullableString(item, "logoImageTag"), 1280);
        var episode = Number(item, "episodeNumber"); var season = Number(item, "seasonNumber");
        return new DemoMedia(id, String(item, "name"), String(item, "originalTitle"), item.TryGetProperty("year", out var year) ? year.ToString() : "",
            item.TryGetProperty("genres", out var genres) && genres.ValueKind == JsonValueKind.Array ? string.Join(" / ", genres.EnumerateArray().Select(x => x.GetString())) : "",
            artwork, String(item, "overview"), progress, episode > 0 ? $"S{season}E{episode}" : null,
            duration > 0 ? (int)Math.Ceiling(duration * (1 - progress / 100) / 60) : null, kind,
            StillArtwork: Image(id, "Thumb", NullableString(item, "thumbImageTag"), 720), BackdropArtwork: backdrop,
            LogoArtwork: logo, DurationSeconds: duration, DetailArtwork: backdrop,
            SeriesId: NullableString(item, "seriesID"), SeasonId: NullableString(item, "seasonID"),
            SeasonNumber: item.TryGetProperty("seasonNumber", out var seasonNumber) && seasonNumber.ValueKind == JsonValueKind.Number ? seasonNumber.GetInt32() : null,
            EpisodeNumber: item.TryGetProperty("episodeNumber", out var episodeNumber) && episodeNumber.ValueKind == JsonValueKind.Number ? episodeNumber.GetInt32() : null,
            Played: isPlayed, CommunityRating: item.TryGetProperty("communityRating", out var rating) && rating.ValueKind == JsonValueKind.Number ? rating.GetDouble() : null,
            SeriesTitle: NullableString(item, "seriesName"),
            TmdbId: long.TryParse(NullableString(item, "tmdbID"), out var tmdb) ? tmdb : null,
            OfficialRating: NullableString(item, "officialRating"),
            Cast: item.TryGetProperty("cast", out var cast) && cast.ValueKind == JsonValueKind.Array ? cast.EnumerateArray().Select(person =>
                new DemoPerson(String(person, "name"), NullableString(person, "role") ?? String(person, "kind"), Image(String(person, "id"), "Primary", null, 360, allowUntagged: true))).ToArray() : []);
    }

    private sealed record CachedImageBase(string Source, string Normalized);
    private volatile CachedImageBase? _cachedImageBase;
    private string ImageBaseUrl()
    {
        var raw = Profile.BaseUrl;
        if (_cachedImageBase is { } cached && cached.Source == raw) return cached.Normalized;
        if (!Uri.TryCreate(raw, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https"))
            throw new InvalidOperationException($"invalid server profile: {raw}");
        var builder = new UriBuilder(uri) { Query = "", Fragment = "" };
        builder.Path = builder.Path.TrimEnd('/');
        var normalized = builder.Uri.AbsoluteUri.TrimEnd('/');
        _cachedImageBase = new CachedImageBase(raw, normalized);
        return normalized;
    }

    private sealed record CachedFnOsImageBase(string Source, string Token, string BaseUrl, int AuthVersion);
    private volatile CachedFnOsImageBase? _cachedFnOsImageBase;
    private string Image(string id, string type, string? tag, int maxWidth = 1280, bool allowUntagged = false)
    {
        if (string.IsNullOrWhiteSpace(id)) return "";
        if (Profile.Kind == "fnos")
        {
            if (string.IsNullOrWhiteSpace(tag)) return "";
            var rawBase = ImageBaseUrl();
            var profileToken = Profile.Token ?? "";
            var authVersion = ImageDiskCache.OriginAuthVersion;
            string baseUrl;
            if (_cachedFnOsImageBase is { } cachedFnOs && cachedFnOs.Source == rawBase && cachedFnOs.Token == profileToken && cachedFnOs.AuthVersion == authVersion)
            {
                baseUrl = cachedFnOs.BaseUrl;
            }
            else
            {
                baseUrl = NormalizeFnOsAddress(rawBase);
                var registeredVersion = authVersion;
                if (!string.IsNullOrWhiteSpace(profileToken) && Uri.TryCreate(baseUrl, UriKind.Absolute, out var origin))
                    registeredVersion = ImageDiskCache.RegisterOriginAuthorization(origin, profileToken, origin.AbsolutePath.TrimEnd('/') + "/api/v1/sys/img/");
                _cachedFnOsImageBase = new CachedFnOsImageBase(rawBase, profileToken, baseUrl, registeredVersion);
            }
            var trimmed = tag.Trim();
            if (trimmed.StartsWith("http://", StringComparison.OrdinalIgnoreCase) || trimmed.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
                return trimmed;
            var clean = trimmed.TrimStart('/');
            return maxWidth > 0 ? $"{baseUrl}/api/v1/sys/img/{clean}?w={maxWidth}" : $"{baseUrl}/api/v1/sys/img/{clean}";
        }
        // Core's cast entries contain person IDs but no image tags. Jellyfin
        // and Emby can serve these portraits by ID without probing media art.
        if (string.IsNullOrWhiteSpace(tag) && !allowUntagged) return "";
        var tagQuery = string.IsNullOrWhiteSpace(tag) ? "" : $"tag={Uri.EscapeDataString(tag)}&";
        var url = $"{ImageBaseUrl()}/Items/{Uri.EscapeDataString(id)}/Images/{Uri.EscapeDataString(type)}?{tagQuery}maxWidth={maxWidth}";
        // BitmapImage cannot supply authentication headers. Keep the token in
        // the in-memory URL; profiles and images are never written to recent files.
        return string.IsNullOrEmpty(Profile.Token) ? url : url + "&api_key=" + Uri.EscapeDataString(Profile.Token);
    }

    /// <summary>章节缩略图地址；没有服务端抽图 tag 时返回空串，由调用方回落到条目横图。</summary>
    public string ChapterImage(string itemId, int index, string? tag, int maxWidth = 400)
    {
        if (Profile.Kind == "fnos" || string.IsNullOrWhiteSpace(itemId) || index < 0 || string.IsNullOrWhiteSpace(tag)) return "";
        var url = $"{ImageBaseUrl()}/Items/{Uri.EscapeDataString(itemId)}/Images/Chapter/{index}?tag={Uri.EscapeDataString(tag)}&maxWidth={maxWidth}";
        return string.IsNullOrEmpty(Profile.Token) ? url : url + "&api_key=" + Uri.EscapeDataString(Profile.Token);
    }
    private static string String(JsonElement value, string key) => NullableString(value, key) ?? "";
    private static string? NullableString(JsonElement value, string key) => value.TryGetProperty(key, out var result) && result.ValueKind == JsonValueKind.String ? result.GetString() : null;
    private static double Number(JsonElement value, string key) => value.TryGetProperty(key, out var result) && result.ValueKind == JsonValueKind.Number ? result.GetDouble() : 0;
}
