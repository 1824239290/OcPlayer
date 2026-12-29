using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Preview;
using OcPlayer.Windows.Services;

internal static partial class Program
{
    private static async Task VerifyStorage(OcpCoreClient core, string data)
    {
        Assert(AppPaths.ResolveDataDirectory("  ") == AppPaths.DefaultDataDirectory, "empty path override resolves to the normal per-user data directory");
        foreach (var invalid in new[] { "relative-data", @"\\attacker.invalid\share\ocplayer", "//attacker.invalid/share/ocplayer", Path.GetPathRoot(data)!, AppContext.BaseDirectory })
        {
            try { AppPaths.ResolveDataDirectory(invalid); throw new Exception("Unsafe data directory accepted"); }
            catch (InvalidOperationException) { Assert(true, "data paths reject relative, UNC, drive-root and install-directory storage"); }
        }
        Assert(!AppPaths.IsWithin(data + "-other", data), "workspace boundary checks reject sibling paths sharing the same prefix");
        var source = Path.Combine(data, "legacy"); var destination = Path.Combine(data, "migrated");
        Directory.CreateDirectory(source); Directory.CreateDirectory(destination);
        File.WriteAllText(Path.Combine(source, "runtime-settings.json"), "legacy-settings");
        File.WriteAllText(Path.Combine(source, "library-sort.json"), "old-sort");
        File.WriteAllText(Path.Combine(destination, "library-sort.json"), "current-sort");
        Directory.CreateDirectory(Path.Combine(source, "Danmaku"));
        File.WriteAllText(Path.Combine(source, "Danmaku", "mapping.json"), "manual-match");
        File.WriteAllText(Path.Combine(source, "Danmaku", "comments-1.json"), "disposable");
        Directory.CreateDirectory(Path.Combine(source, "Images")); File.WriteAllText(Path.Combine(source, "Images", "old.image"), "disposable");
        using (var database = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = Path.Combine(source, "Media.sqlite"), Pooling = false }.ToString()))
        {
            database.Open(); using var command = database.CreateCommand();
            command.CommandText = "PRAGMA journal_mode=WAL; CREATE TABLE snapshot(value INTEGER); INSERT INTO snapshot VALUES(42);"; command.ExecuteNonQuery();
            Assert(File.Exists(Path.Combine(source, "Media.sqlite-wal")), "migration fixture has committed data in a live SQLite WAL");
            Assert(AppDataMigration.Import(source, destination) == 3, "migration imports missing durable settings, manual matches and a consistent database snapshot");
            using var copied = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = Path.Combine(destination, "Media.sqlite"), Pooling = false }.ToString()); copied.Open();
            using var check = copied.CreateCommand(); check.CommandText = "SELECT value FROM snapshot";
            Assert(Convert.ToInt64(check.ExecuteScalar()) == 42, "database migration includes committed WAL rows while the old database is open");
        }
        Assert(File.ReadAllText(Path.Combine(destination, "library-sort.json")) == "current-sort" && File.ReadAllText(Path.Combine(source, "runtime-settings.json")) == "legacy-settings",
            "migration preserves existing destination preferences and the complete source store");
        Assert(!Directory.Exists(Path.Combine(destination, "Images")) && !File.Exists(Path.Combine(destination, "Danmaku", "comments-1.json")), "migration excludes downloaded images and disposable comments");
        File.Delete(Path.Combine(destination, "runtime-settings.json"));
        Assert(AppDataMigration.Import(source, destination) == 0 && !File.Exists(Path.Combine(destination, "runtime-settings.json")), "completed migration never resurrects subsequently deleted settings");

        var windowPrefsDir = Path.Combine(data, "window-prefs");
        var emptyWindowPrefs = WindowPreferences.Load(windowPrefsDir);
        Assert(emptyWindowPrefs.Width is null && emptyWindowPrefs.Height is null && !emptyWindowPrefs.IsMaximized,
            "window preferences default to unset when file is absent");
        var customWindowPrefs = new WindowPreferences(1400, 900, 100, 150, true);
        customWindowPrefs.Save(windowPrefsDir);
        var loadedWindowPrefs = WindowPreferences.Load(windowPrefsDir);
        Assert(loadedWindowPrefs == customWindowPrefs, "window preferences persist and reload dimensions, position and maximized state");
        File.WriteAllText(Path.Combine(windowPrefsDir, "window-preferences.json"), "{ invalid json");
        Assert(WindowPreferences.Load(windowPrefsDir) == new WindowPreferences(), "damaged window preferences safely fall back to default");

        var quota = Path.Combine(data, "quota"); Directory.CreateDirectory(quota);
        var older = Path.Combine(quota, "old.cache"); var newer = Path.Combine(quota, "new.cache");
        File.WriteAllBytes(older, new byte[12]); File.SetLastWriteTimeUtc(older, DateTime.UtcNow.AddDays(-2)); File.WriteAllBytes(newer, new byte[12]);
        File.WriteAllText(Path.Combine(quota, "mapping.json"), "preserve");
        CacheFiles.Prune(quota, 12, x => x.Extension == ".cache");
        Assert(!File.Exists(older) && File.Exists(newer) && File.Exists(Path.Combine(quota, "mapping.json")), "disk eviction removes oldest disposable files while retaining durable mappings");
        var partial = Path.Combine(quota, "old.tmp"); File.WriteAllText(partial, "partial"); File.SetLastWriteTimeUtc(partial, DateTime.UtcNow.AddDays(-2));
        CacheFiles.Prune(quota, 12, x => x.Extension == ".cache", force: true); Assert(!File.Exists(partial), "maintenance removes abandoned partial downloads");

        var a = new BrowserCache(new ServerProfile("storage-a", "jellyfin", "http://localhost", "user-1"));
        var a2 = new BrowserCache(new ServerProfile("storage-a", "jellyfin", "http://localhost", "user-2"));
        var b = new BrowserCache(new ServerProfile("storage-b", "jellyfin", "http://localhost", "user-1"));
        var payload = new Dictionary<string, string> { ["name"] = "fixture" }; var stale = a.Revision;
        a.Save("home", payload); a2.Save("home", payload); b.Save("home", payload);
        BrowserCache.ClearServer("storage-a"); a.Save("delayed", payload, stale);
        Assert(a.Read<Dictionary<string, string>>("home") is null && a2.Read<Dictionary<string, string>>("home") is null
            && b.Read<Dictionary<string, string>>("home") is not null, "clearing a server removes all its users' browser files while preserving other servers");
        Assert(a.Read<Dictionary<string, string>>("delayed") is null, "requests started before cache clear cannot repopulate browser metadata");
        var serverCachePath = Path.Combine(BrowserCache.DirectoryPath, Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes("storage-a"))));
        Task pendingCacheWrite;
        lock (CacheFiles.For(serverCachePath).Gate)
        {
            pendingCacheWrite = a.SaveAsync("pending", payload);
            Assert(!pendingCacheWrite.IsCompleted, "cache writes return without waiting for disk access or the cache lock");
            BrowserCache.ClearServer("storage-a");
        }
        await pendingCacheWrite;
        Assert(await a.ReadAsync<Dictionary<string, string>>("pending") is null, "clearing metadata invalidates an already queued background write");
        Task olderWrite, newerWrite;
        lock (CacheFiles.For(serverCachePath).Gate)
        {
            olderWrite = a.SaveAsync("latest", new Dictionary<string, string> { ["name"] = "older" });
            newerWrite = a.SaveAsync("latest", new Dictionary<string, string> { ["name"] = "newer" });
        }
        await Task.WhenAll(olderWrite, newerWrite);
        Assert((await a.ReadAsync<Dictionary<string, string>>("latest"))?.Value["name"] == "newer", "queued writes for the same catalog cannot restore an older snapshot");
        foreach (var tenant in new[] { "storage-a", "storage-a:user-1", "storage-b:user-1" })
            PlaybackSession.Require(core.Call("cache.saveItems", new { tenantId = tenant, items = new[] { new { id = "item", name = "Fixture", kind = "movie" } }, now = 10, requestStartedAt = 9 }));
        CoreRuntime.ClearServerMetadata(core, new ServerProfile("storage-a", "jellyfin", "http://localhost", "user-1"));
        Assert(!PlaybackSession.Require(core.Call("cache.hasContent", new { tenantId = "storage-a" })).GetBoolean()
            && !PlaybackSession.Require(core.Call("cache.hasContent", new { tenantId = "storage-a:user-1" })).GetBoolean()
            && PlaybackSession.Require(core.Call("cache.hasContent", new { tenantId = "storage-b:user-1" })).GetBoolean(),
            "metadata clear removes both migrated and current-account database tenants without touching other servers");

        Directory.CreateDirectory(ServerSubtitleService.DirectoryPath);
        File.WriteAllText(Path.Combine(ServerSubtitleService.DirectoryPath, "fixture.srt"), "subtitle");
        ServerSubtitleService.Clear(); Assert(ServerSubtitleService.UsedBytes == 0, "subtitle clear removes actual downloaded subtitle files");
        var aliasStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var service = new DanmakuService(core, data, new DanmakuSettings(() => null, _ => { }), aliasProvider: async (_, token) =>
        { aliasStarted.TrySetResult(); await Task.Delay(Timeout.Infinite, token); return []; }, introProvidersEnabled: false);
        PlaybackSession.Require(core.Call("danmakuCache.setEpisodeMatch", new { mediaID = "manual", payloadJSON = new { episodeID = 1, shiftSeconds = 5 } }));
        PlaybackSession.Require(core.Call("danmakuCache.setComments", new { episodeID = 1, payloadJSON = new[] { new { p = "0,1,16777215", m = "cached comment" } } }));
        var mediaPath = Path.Combine(data, "storage-media.mkv"); File.WriteAllText(mediaPath, "fixture");
        var media = new DemoMedia("waiting", "Storage title", "", "", "", "", "");
        var pending = service.Load(service.Context(media, new PlaybackSource(media.Id, media.Title, mediaPath)), false, null, default);
        await aliasStarted.Task.WaitAsync(TimeSpan.FromSeconds(5)); await service.ClearComments();
        try { await pending; throw new Exception("Pending load was not cancelled"); } catch (OperationCanceledException) { }
        var match = PlaybackSession.Require(core.Call("danmakuCache.episodeMatch", new { mediaID = "manual" }));
        Assert(service.UsedBytes == 0 && Json.Text(match, "payloadJSON").Contains("episodeID"), "danmaku clear drains pending loads and retains manual episode corrections");

        using var fixture = new StorageHttpFixture();
        var first = ImageDiskCache.Resolve(fixture.Url); var second = ImageDiskCache.Resolve(fixture.Url);
        await fixture.Started.Task.WaitAsync(TimeSpan.FromSeconds(5)); var clearing = ImageDiskCache.Clear();
        Assert(await ImageDiskCache.Resolve(fixture.Url) == fixture.Url, "new image cache requests bypass disk while a clear is in progress");
        fixture.Release.TrySetResult(); await clearing; await Task.WhenAll(first, second);
        Assert(fixture.Requests == 1 && ImageDiskCache.UsedBytes == 0, "image downloads are deduplicated and cannot write back after clear");

        using var cachedFixture = new RepeatingImageFixture();
        var cachedPath = await ImageDiskCache.Resolve(cachedFixture.Url);
        Assert(File.Exists(cachedPath) && cachedFixture.Requests == 1, "image is cached to disk on initial download");
        for (var i = 0; i < 16; i++)
        {
            using var cancel = new CancellationTokenSource();
            var hit = ImageDiskCache.Resolve(cachedFixture.Url, cancel.Token);
            if (i % 2 == 0 || i == 15) cancel.Cancel();
            try { await hit; } catch (OperationCanceledException) { }
        }
        await ImageDiskCache.Clear();
        Assert(ImageDiskCache.UsedBytes == 0 && !File.Exists(cachedPath), "clearing removes cached image even after cancelled cache-hit lookups");
        var resolvedAfterClear = await ImageDiskCache.Resolve(cachedFixture.Url);
        Assert(File.Exists(resolvedAfterClear) && cachedFixture.Requests == 2, "image lookup after clear does not reuse a stale deleted inflight entry");
        await ImageDiskCache.Clear();

        using var authFixture = new AuthImageFixture();
        var staleUrl = authFixture.Url + "?api_key=stale";
        var freshUrl = authFixture.Url + "?api_key=fresh";
        var staleTask = ImageDiskCache.Resolve(staleUrl);
        await authFixture.FirstStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var freshTask = ImageDiskCache.Resolve(freshUrl);
        authFixture.ReleaseFirst.TrySetResult();
        var staleResolved = await staleTask;
        var freshResolved = await freshTask;
        Assert(staleResolved == staleUrl && File.Exists(freshResolved) && authFixture.Requests == 2, "coalesced image lookup with newer api_key retries instead of inheriting stale 401 URL");
        await ImageDiskCache.Clear();

        using var sharedAuthFixture = new AuthImageFixture();
        var sharedA = sharedAuthFixture.Url + "?api_key=fresh";
        var sharedB = sharedAuthFixture.Url + "?api_key=other";
        var sharedTaskA = ImageDiskCache.Resolve(sharedA);
        await sharedAuthFixture.FirstStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var sharedTaskB = ImageDiskCache.Resolve(sharedB);
        sharedAuthFixture.ReleaseFirst.TrySetResult();
        var sharedPathA = await sharedTaskA;
        var sharedPathB = await sharedTaskB;
        Assert(File.Exists(sharedPathA) && sharedPathA == sharedPathB && sharedAuthFixture.Requests == 1,
            "successful image lookup coalesces concurrent requests across api_key values");
        await ImageDiskCache.Clear();

        using var failingAuthFixture = new AuthImageFixture();
        var bad1Url = failingAuthFixture.Url + "?api_key=stale-a";
        var bad2Url = failingAuthFixture.Url + "?api_key=stale-b";
        var bad1Task = ImageDiskCache.Resolve(bad1Url);
        await failingAuthFixture.FirstStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var bad2Task = ImageDiskCache.Resolve(bad2Url);
        failingAuthFixture.ReleaseFirst.TrySetResult();
        Assert(await bad1Task == bad1Url && await bad2Task == bad2Url, "failed coalesced image lookups return each caller's own URL without leaking another api_key");

        using var headerAuthFixture = new AuthImageFixture();
        var headerOrigin = new Uri(headerAuthFixture.Url);
        ImageDiskCache.RegisterOriginAuthorization(headerOrigin, "stale-header-token", "/");
        var headerTask1 = ImageDiskCache.Resolve(headerAuthFixture.Url);
        await headerAuthFixture.FirstStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
        ImageDiskCache.RegisterOriginAuthorization(headerOrigin, "fresh-header-token", "/");
        var headerTask2 = ImageDiskCache.Resolve(headerAuthFixture.Url);
        headerAuthFixture.ReleaseFirst.TrySetResult();
        var headerPath2 = await headerTask2;
        _ = await headerTask1;
        Assert(File.Exists(headerPath2), "coalesced origin-authorized image lookup retries after token refresh");
        await ImageDiskCache.Clear();
        ImageDiskCache.ClearOriginAuthorizations();

        var authOrigin = new Uri("https://fnos.storage-test.invalid:5666");
        var v0 = ImageDiskCache.OriginAuthVersion;
        var v1 = ImageDiskCache.RegisterOriginAuthorization(authOrigin, "token-a", "/v/api/v1/sys/img/");
        var v1Repeat = ImageDiskCache.RegisterOriginAuthorization(authOrigin, "token-a", "/v/api/v1/sys/img/");
        var v2 = ImageDiskCache.RegisterOriginAuthorization(authOrigin, "token-b", "/v/api/v1/sys/img/");
        var v3 = ImageDiskCache.RegisterOriginAuthorization(authOrigin, null, "/v/api/v1/sys/img/");
        var v3Repeat = ImageDiskCache.RegisterOriginAuthorization(authOrigin, null, "/v/api/v1/sys/img/");
        ImageDiskCache.ClearOriginAuthorizations();
        var v4 = ImageDiskCache.OriginAuthVersion;
        Assert(v1 > v0 && v1Repeat == v1 && v2 > v1 && v3 > v2 && v3Repeat == v3 && v4 > v3,
            "origin authorization version increments on change, removal, and clear while staying stable on idempotent calls");

        using var statusFixture = new StatusImageFixture();
        var notFoundOutcome = await ImageDiskCache.ResolveDetailed(statusFixture.Url + "?status=404");
        Assert(!notFoundOutcome.ResolvedToFile && !notFoundOutcome.RetryableFailure,
            "HTTP 404 image response is treated as definitive missing artwork rather than retryable host failure");
        var unavailableOutcome = await ImageDiskCache.ResolveDetailed(statusFixture.Url + "?status=503");
        Assert(!unavailableOutcome.ResolvedToFile && unavailableOutcome.RetryableFailure,
            "HTTP 503 image response is marked retryable so cards recover once the host comes back");
        var recoveryUrl = "https://recovery-probe.storage-test.invalid:8096/Items/a/Images/Primary";
        var recoveryEpoch = ImageDiskCache.HostRecoveryEpoch(recoveryUrl);
        var recoveryWaiter = ImageDiskCache.WaitForHostRecovery(recoveryUrl, recoveryEpoch);
        ImageDiskCache.MarkHostReachable("https://recovery-probe.storage-test.invalid:8096");
        Assert(await recoveryWaiter.WaitAsync(TimeSpan.FromSeconds(5)),
            "marking a host reachable wakes waiting failed image loaders");
        Assert(await ImageDiskCache.WaitForHostRecovery(recoveryUrl, recoveryEpoch).WaitAsync(TimeSpan.FromSeconds(5)),
            "waiters entering with a stale epoch after host recovery return immediately without hanging");
        using var cancelWaitCts = new CancellationTokenSource();
        var cancelWaiter = ImageDiskCache.WaitForHostRecovery(recoveryUrl, ImageDiskCache.HostRecoveryEpoch(recoveryUrl), cancelWaitCts.Token);
        cancelWaitCts.Cancel();
        Assert(!await cancelWaiter.WaitAsync(TimeSpan.FromSeconds(5)),
            "cancelled host recovery waiters complete promptly with false");
        await ImageDiskCache.Clear();

        AppDiagnostics.Clear();
        AppDiagnostics.Write("error", "sync-error-probe");
        Assert(File.Exists(AppDiagnostics.FilePath) && File.ReadAllText(AppDiagnostics.FilePath).Contains("sync-error-probe", StringComparison.Ordinal),
            "error diagnostic entries flush synchronously to disk before process crashes");
        AppDiagnostics.Clear();
    }

    private sealed class StorageHttpFixture : IDisposable
    {
        private readonly TcpListener _listener = new(IPAddress.Loopback, 0);
        public string Url { get; }
        public int Requests;
        public TaskCompletionSource Started { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public TaskCompletionSource Release { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public StorageHttpFixture()
        {
            _listener.Start(); var port = ((IPEndPoint)_listener.LocalEndpoint).Port;
            Url = $"http://127.0.0.1:{port}/image.jpg";
            _ = Serve();
        }
        private async Task Serve()
        {
            try {
                using var client = await _listener.AcceptTcpClientAsync(); using var stream = client.GetStream();
                using var reader = new StreamReader(stream, System.Text.Encoding.ASCII, leaveOpen: true);
                while (await reader.ReadLineAsync() is { Length: > 0 }) { }
                Interlocked.Increment(ref Requests); Started.TrySetResult(); await Release.Task;
                await stream.WriteAsync(System.Text.Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\n"));
                await stream.WriteAsync(new byte[] { 1, 2, 3, 4 });
            }
            catch (Exception ex) when (ex is IOException or SocketException or ObjectDisposedException) { }
        }
        public void Dispose() { Release.TrySetResult(); _listener.Stop(); }
    }

    private sealed class RepeatingImageFixture : IDisposable
    {
        private readonly TcpListener _listener = new(IPAddress.Loopback, 0);
        private readonly CancellationTokenSource _stop = new();
        public string Url { get; }
        public int Requests;
        public RepeatingImageFixture()
        {
            _listener.Start(); var port = ((IPEndPoint)_listener.LocalEndpoint).Port;
            Url = $"http://127.0.0.1:{port}/repeating.jpg";
            _ = Serve();
        }
        private async Task Serve()
        {
            try
            {
                while (!_stop.IsCancellationRequested)
                {
                    using var client = await _listener.AcceptTcpClientAsync(_stop.Token);
                    using var stream = client.GetStream();
                    using var reader = new StreamReader(stream, System.Text.Encoding.ASCII, leaveOpen: true);
                    while (await reader.ReadLineAsync(_stop.Token) is { Length: > 0 }) { }
                    Interlocked.Increment(ref Requests);
                    await stream.WriteAsync(System.Text.Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\n"), _stop.Token);
                    await stream.WriteAsync(new byte[] { 1, 2, 3, 4 }, _stop.Token);
                }
            }
            catch (Exception ex) when (ex is OperationCanceledException or IOException or SocketException or ObjectDisposedException) { }
        }
        public void Dispose() { _stop.Cancel(); _listener.Stop(); _stop.Dispose(); }
    }

    private sealed class AuthImageFixture : IDisposable
    {
        private readonly TcpListener _listener = new(IPAddress.Loopback, 0);
        private readonly CancellationTokenSource _stop = new();
        private int _requests;
        public int Requests => Volatile.Read(ref _requests);
        public string Url { get; }
        public TaskCompletionSource FirstStarted { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public TaskCompletionSource ReleaseFirst { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public AuthImageFixture()
        {
            _listener.Start(); var port = ((IPEndPoint)_listener.LocalEndpoint).Port;
            Url = $"http://127.0.0.1:{port}/auth-image.jpg";
            _ = Serve();
        }
        private async Task Serve()
        {
            try
            {
                while (!_stop.IsCancellationRequested)
                {
                    using var client = await _listener.AcceptTcpClientAsync(_stop.Token);
                    using var stream = client.GetStream();
                    using var reader = new StreamReader(stream, System.Text.Encoding.ASCII, leaveOpen: true);
                    var requestLine = await reader.ReadLineAsync(_stop.Token) ?? "";
                    string? authorization = null;
                    while (await reader.ReadLineAsync(_stop.Token) is { Length: > 0 } header)
                    {
                        if (header.StartsWith("Authorization:", StringComparison.OrdinalIgnoreCase))
                            authorization = header["Authorization:".Length..].Trim();
                    }
                    if (Interlocked.Increment(ref _requests) == 1)
                    {
                        FirstStarted.TrySetResult();
                        await ReleaseFirst.Task.WaitAsync(_stop.Token);
                    }
                    if (requestLine.Contains("api_key=fresh", StringComparison.Ordinal)
                        || string.Equals(authorization, "fresh-header-token", StringComparison.Ordinal))
                    {
                        await stream.WriteAsync(System.Text.Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\n"), _stop.Token);
                        await stream.WriteAsync(new byte[] { 5, 6, 7, 8 }, _stop.Token);
                    }
                    else
                    {
                        await stream.WriteAsync(System.Text.Encoding.ASCII.GetBytes("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"), _stop.Token);
                    }
                }
            }
            catch (Exception ex) when (ex is OperationCanceledException or IOException or SocketException or ObjectDisposedException) { }
        }
        public void Dispose() { ReleaseFirst.TrySetResult(); _stop.Cancel(); _listener.Stop(); _stop.Dispose(); }
    }

    private sealed class StatusImageFixture : IDisposable
    {
        private readonly TcpListener _listener = new(IPAddress.Loopback, 0);
        private readonly CancellationTokenSource _stop = new();
        public string Url { get; }
        public StatusImageFixture()
        {
            _listener.Start(); var port = ((IPEndPoint)_listener.LocalEndpoint).Port;
            Url = $"http://127.0.0.1:{port}/status-image.jpg";
            _ = Serve();
        }
        private async Task Serve()
        {
            try
            {
                while (!_stop.IsCancellationRequested)
                {
                    using var client = await _listener.AcceptTcpClientAsync(_stop.Token);
                    using var stream = client.GetStream();
                    using var reader = new StreamReader(stream, System.Text.Encoding.ASCII, leaveOpen: true);
                    var requestLine = await reader.ReadLineAsync(_stop.Token) ?? "";
                    while (await reader.ReadLineAsync(_stop.Token) is { Length: > 0 }) { }
                    var statusLine = requestLine.Contains("status=503", StringComparison.Ordinal)
                        ? "HTTP/1.1 503 Service Unavailable"
                        : "HTTP/1.1 404 Not Found";
                    await stream.WriteAsync(System.Text.Encoding.ASCII.GetBytes($"{statusLine}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"), _stop.Token);
                }
            }
            catch (Exception ex) when (ex is OperationCanceledException or IOException or SocketException or ObjectDisposedException) { }
        }
        public void Dispose() { _stop.Cancel(); _listener.Stop(); _stop.Dispose(); }
    }
}
